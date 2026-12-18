// garage-sync: jämför (och i live-läge sätter) regnummerlistan på avtalen i garageportalen
// (Giantleap, helsingborg-permit.giantleap.no) med det ParkeringsApp räknat ut.
//
// STANDARD ÄR TORRKÖRNING. Portalen skrivs bara om ALLA gäller:
//   - app_config.garage_sync_mode = 'live'
//   - secret GIANTLEAP_ALLOW_WRITE = 'true'
//   - slot = 'evening' eller 'late', avtalet finns i GIANTLEAP_AGREEMENTS och listan klarar valideringen
//
// Secrets (supabase secrets set ...):
//   GIANTLEAP_USER, GIANTLEAP_PASSWORD  inloggning till portalen (testkontot)
//   GIANTLEAP_AGREEMENTS                (valfri) avtals-id:n som får röras, kommaseparerade. Standard: DEFAULT_AGREEMENTS
//   GARAGE_SYNC_SECRET                  (valfri) delad nyckel. Saknas den läses 'garage_sync_secret' ur Vault
//   GIANTLEAP_ALLOW_WRITE               utelämna (eller 'false') = får aldrig skriva
//
// Anrop: POST {"slot": "evening" | "morning" | "late" | "inspect", "day"?: "YYYY-MM-DD"} med header x-sync-secret.
//   late: sen bokning, byter för "day" (idag eller imorgon) direkt.
//   inspect: bara läser avtalen och returnerar dem som JSON (ingen Teams, ingen logg).
//
// Portalens API är odokumenterat (läst ur portalens egen JavaScript 2026-12-16):
//   POST /api/public/biz/authenticate.json {userName, password} -> {resultCode, token}
//   GET  /api/biz/parking/agreement/{id}.json                  -> {parkingAgreement: {plateNumbers, maxPlateNumbers, ...}}
//   POST /api/biz/parking/agreement/{id}/platenumber.json {plateNumbers: [...]}  (ersätter hela listan)
//   POST /api/public/admin/logout.json
//   Header X-Token: <token>. Svar med resultCode != 'SUCCESS' är fel.

import { createClient } from "npm:@supabase/supabase-js@2";

const BASE = Deno.env.get("GIANTLEAP_BASE_URL") || "https://helsingborg-permit.giantleap.no/api/"; // överstyrs bara i test
// De två avtalen i Sundstorgsgaraget (vitlista – inga andra avtal rörs)
const DEFAULT_AGREEMENTS = ["ae7f916ca1ca358b01a22e7a60aa18d2", "ae7f916ca24087d701a27ef7b5780633"];
const PLATE_RE = /^[A-ZÅÄÖ0-9]{2,8}$/;

const env = (k: string) => Deno.env.get(k) ?? "";
const norm = (p: string) => String(p ?? "").toUpperCase().replace(/[^A-ZÅÄÖ0-9]/g, "");
const fmt = (p: string) => /^[A-ZÅÄÖ]{3}[0-9]{2}[A-Z0-9]$/.test(p) ? `${p.slice(0, 3)} ${p.slice(3)}` : p;
const list = (ps: string[]) => ps.length ? ps.map(fmt).join(", ") : "(tom)";

type Agreement = { id: string; plateNumbers: string[]; maxPlateNumbers: number | null; raw: Record<string, unknown> };

class Portal {
  token = "";
  async call(method: "GET" | "POST", path: string, body?: unknown) {
    const res = await fetch(BASE + path, {
      method,
      headers: {
        "Accept": "application/json",
        "Content-Type": "application/json",
        "X-GLTLocale": "sv",
        ...(this.token ? { "X-Token": this.token } : {}),
      },
      body: body === undefined ? undefined : JSON.stringify(body),
      signal: AbortSignal.timeout(20000),
    });
    const text = await res.text();
    if (res.status === 401) throw new Error(`Portalen: ej inloggad (401) på ${path}`);
    if (res.status === 429 || res.status === 503) throw new Error(`Portalen är upptagen (${res.status})`);
    if (!res.ok) throw new Error(`Portalen svarade ${res.status} på ${path}`);
    let data: Record<string, unknown>;
    try { data = JSON.parse(text); } catch { throw new Error(`Portalen gav inte JSON på ${path} (CAPTCHA eller ändrat API?)`); }
    if (data.resultCode !== "SUCCESS") throw new Error(`Portalen: ${data.errorMessage ?? data.errorCode ?? "okänt fel"} (${path})`);
    return data;
  }
  async login() {
    const d = await this.call("POST", "public/biz/authenticate.json", { userName: env("GIANTLEAP_USER"), password: env("GIANTLEAP_PASSWORD") });
    if (d.requiresSmsAuthentication || d.requiresSmsAuthenticationSetup) throw new Error("Kontot kräver SMS-verifiering, kan inte köras automatiskt");
    if (typeof d.token !== "string" || !d.token) throw new Error("Inloggningen gav ingen token");
    this.token = d.token;
  }
  async logout() {
    if (!this.token) return;
    try { await this.call("POST", "public/admin/logout.json"); } catch { /* spelar ingen roll */ }
    this.token = "";
  }
  async agreement(id: string): Promise<Agreement> {
    const d = await this.call("GET", `biz/parking/agreement/${encodeURIComponent(id)}.json`);
    const a = (d.parkingAgreement ?? {}) as Record<string, unknown>;
    const plates = Array.isArray(a.plateNumbers) ? (a.plateNumbers as unknown[]).map((p) => norm(String(p))) : null;
    if (!plates) throw new Error(`Avtal ${id}: hittar ingen regnummerlista i svaret`);
    const max = typeof a.maxPlateNumbers === "number" ? a.maxPlateNumbers : null;
    return { id, plateNumbers: plates, maxPlateNumbers: max, raw: a };
  }
  async setPlates(id: string, plates: string[]) {
    await this.call("POST", `biz/parking/agreement/${encodeURIComponent(id)}/platenumber.json`, { plateNumbers: plates });
  }
}

const sameSet = (a: string[], b: string[]) => a.length === b.length && [...a].sort().join() === [...b].sort().join();

function stockholmDate(offsetDays: number) {
  const d = new Date(Date.now() + offsetDays * 86400000);
  return new Intl.DateTimeFormat("sv-SE", { timeZone: "Europe/Stockholm" }).format(d); // YYYY-MM-DD
}

Deno.serve(async (req) => {
  const db = createClient(env("SUPABASE_URL"), env("SUPABASE_SERVICE_ROLE_KEY"), { auth: { persistSession: false } });
  let secret = env("GARAGE_SYNC_SECRET");
  if (!secret) {
    const { data } = await db.rpc("park_garage_sync_secret");
    secret = typeof data === "string" ? data : "";
  }
  if (!secret || req.headers.get("x-sync-secret") !== secret) return new Response("forbidden", { status: 403 });

  const { slot = "evening", day: reqDay } = await req.json().catch(() => ({}));
  if (!["evening", "morning", "late", "inspect"].includes(slot)) return new Response("bad slot", { status: 400 });
  if (slot === "late" && ![stockholmDate(0), stockholmDate(1)].includes(reqDay)) return new Response("bad day", { status: 400 });

  const fromEnv = env("GIANTLEAP_AGREEMENTS").split(",").map((s) => s.trim()).filter(Boolean);
  const whitelist = fromEnv.length ? fromEnv : DEFAULT_AGREEMENTS;
  const portal = new Portal();

  // inspect: bara läs avtalen, inget annat
  if (slot === "inspect") {
    try {
      await portal.login();
      const out = [];
      for (const id of whitelist) {
        const a = await portal.agreement(id);
        out.push({ id, plateNumbers: a.plateNumbers, maxPlateNumbers: a.maxPlateNumbers, type: a.raw.type, name: a.raw.name ?? a.raw.productName ?? null });
      }
      return Response.json({ ok: true, agreements: out });
    } catch (e) {
      return Response.json({ ok: false, error: String((e as Error).message ?? e) }, { status: 502 });
    } finally {
      await portal.logout();
    }
  }

  const { data: cfg } = await db.from("app_config").select("value").eq("key", "garage_sync_mode").maybeSingle();
  const mode = cfg?.value ?? "off";
  if (mode === "off") return Response.json({ ok: true, skipped: "mode off" });
  const mayWrite = mode === "live" && env("GIANTLEAP_ALLOW_WRITE") === "true" && (slot === "evening" || slot === "late");

  const day: string = slot === "late" ? reqDay : slot === "evening" ? stockholmDate(1) : stockholmDate(0);
  const log = (row: Record<string, unknown>) => db.from("garage_sync_log").insert({ slot, day, mode: mayWrite ? "live" : "dry", ...row });
  const teams = (title: string, lines: string[]) => db.rpc("park_post_teams", { p_title: title, p_lines: lines });

  const report: string[] = [];
  const done: string[] = [];   // rader för Klart-bekräftelsen
  let problems = 0, changes = 0;

  try {
    const { data: wanted, error } = await db.rpc("park_garage_wanted", { p_day: day });
    if (error) throw new Error(`Databasen: ${error.message}`);
    if (!wanted?.length) throw new Error("Inga tillstånd är kopplade till något avtal (permits.giantleap_agreement)");

    await portal.login();

    for (const w of wanted as { agreement: string; plates: string[]; permit_names: string[] }[]) {
      const want = [...new Set((w.plates ?? []).map(norm))];
      const label = w.permit_names.join(" + ");
      try {
        if (!whitelist.includes(w.agreement)) throw new Error(`avtalet ${w.agreement} finns inte i vitlistan`);
        const a = await portal.agreement(w.agreement);
        const before = a.plateNumbers;

        if (sameSet(before, want)) {
          await log({ agreement: w.agreement, portal: before, wanted: want, action: "ok" });
          report.push(`✅ ${label}: stämmer (${list(before)})`);
          continue;
        }

        const add = want.filter((p) => !before.includes(p));
        const del = before.filter((p) => !want.includes(p));
        const diff = [del.length ? `ta bort ${list(del)}` : "", add.length ? `lägg till ${list(add)}` : ""].filter(Boolean).join(", ");

        // Skyddsräcken – gäller även torrkörning så att vi ser om något skulle stoppas
        const bad = want.filter((p) => !PLATE_RE.test(p));
        let blocked = "";
        if (want.length === 0) blocked = "appen ger en tom lista";
        else if (bad.length) blocked = `ogiltiga regnummer: ${bad.join(", ")}`;
        else if (a.maxPlateNumbers !== null && want.length > a.maxPlateNumbers) blocked = `${want.length} regnummer men avtalet tillåter ${a.maxPlateNumbers}`;

        if (slot === "morning") {
          problems++;
          await log({ agreement: w.agreement, portal: before, wanted: want, action: "mismatch", message: diff });
          report.push(`⚠️ ${label}: portalen har ${list(before)} men idag ska ${list(want)} stå där (${diff})`);
        } else if (blocked) {
          problems++;
          await log({ agreement: w.agreement, portal: before, wanted: want, action: "skipped", message: blocked });
          report.push(`⛔ ${label}: ändras inte – ${blocked}`);
        } else if (!mayWrite) {
          changes++;
          await log({ agreement: w.agreement, portal: before, wanted: want, action: "would_change", message: diff });
          report.push(`🧪 ${label}: ${diff} → blir ${list(want)}`);
        } else {
          await portal.setPlates(w.agreement, want);
          const after = (await portal.agreement(w.agreement)).plateNumbers;
          if (!sameSet(after, want)) throw new Error(`sparat men portalen visar ${list(after)}`);
          const { data: lines } = await db.rpc("park_garage_applied", { p_day: day, p_agreement: w.agreement });
          if (Array.isArray(lines)) done.push(...lines);
          changes++;
          await log({ agreement: w.agreement, portal: before, wanted: want, action: "changed", message: diff });
          report.push(`✅ ${label}: ändrat, ${diff} → ${list(want)}`);
        }
      } catch (e) {
        problems++;
        const msg = String((e as Error).message ?? e);
        await log({ agreement: w.agreement, wanted: want, action: "error", message: msg });
        report.push(`❌ ${label}: ${msg}`);
      }
    }
  } catch (e) {
    problems++;
    const msg = String((e as Error).message ?? e);
    await log({ action: "error", message: msg });
    report.push(`❌ ${msg}`);
  } finally {
    await portal.logout();
  }

  // Teams: bara när något ändrats/skulle ändras eller gick fel
  const when = slot === "late" ? "Sen bokning" : slot === "morning" ? "Morgonkontroll" : "Garagesynk";
  const clock = new Intl.DateTimeFormat("sv-SE", { timeZone: "Europe/Stockholm", hour: "2-digit", minute: "2-digit" }).format(new Date());
  if (problems) {
    const title = slot === "morning" ? "Garageportalen stämmer inte med dagens bokningar" : `${when}: något behöver kollas – byt manuellt`;
    await teams(title, report);
  } else if (mayWrite && done.length) {
    const title = done.length === 1
      ? `Klart: ${done[0].replace(/^\*\*(.+?):\*\*.*$/, "$1")} ändrat i parkeringssystemet`
      : `Klart: ${done.length} tillstånd ändrade i parkeringssystemet`;
    await teams(title, [...done, `Ändrat automatiskt kl ${clock}${slot === "late" ? " (sen bokning)" : ""}.`]);
  } else if (!mayWrite && changes) {
    await teams(`${when} (torrkörning, inget ändrat)`, report);
  }
  return Response.json({ ok: problems === 0, slot, day, mode: mayWrite ? "live" : "dry", report });
});
