# ParkeringsApp – Sundstorgsgaraget plan 2

Mobilwebbapp där kollegorna bokar de tre p-platserna dagen innan (först till kvarn),
registrerar sina regnummer (flera per person går bra) och där Claes ser vilka regnummer
som behöver bytas i garagets parkeringssystem.

## Filer
| Fil | Vad |
|---|---|
| `src/app.html` | Själva appen (HTML/CSS/JS, inga beroenden) |
| `build.sh` | Bygger `public/index.html` (kör `sh build.sh`) |
| `public/index.html` | Byggs av `build.sh` (ignoreras av git) |
| `supabase/migrations/` | Databasen som Supabase CLI-migrationer (`supabase db push`) |
| `supabase/schema.sql` | Samma databas som ett skript för SQL Editor, inkl. gruppkod |
| `vercel.json` | Vercel bygger med `sh build.sh` och publicerar `public/` |

## Regler som är inbyggda
- Bokning går för **idag och imorgon**. Först till kvarn, en plats per person och dag.
- Tre platser ("tillstånd") sedan 2026-12-10 (migration `20261210170000_tredje_platsen.sql`). Fler läggs till med en rad i tabellen `permits`.
- **Platserna är inte numrerade.** En bokning gäller "en plats" ur poolen och kapaciteten räknas per dag.
  Vilket tillstånd i garagets system en bil hamnar på räknas ut (`park_day_plan` i databasen, `changesFor` i appen):
  en bil som redan ligger registrerad behåller sitt tillstånd, övriga bilar får de lediga i bokningsordning.
  Då blir det inga onödiga byten bara för att någon bokade "fel" plats.
- Varje plats har ett "regnummer i systemet". Står det något annat på morgondagens bokning
  hamnar det i Claes lista **Att ändra**. När han bytt i garagets system trycker han **Klart**.
- Ingen bokning en dag = inget byte behövs, regnumret ligger kvar.
- Inloggning: en gemensam gruppkod + välj sitt namn. Claes är markerad som administratör.
  (Enkelt med flit för 4–6 kollegor. Byt till e-postinloggning om fler ska in.)

## Driftsättning (ca 15 min)
1. **Supabase:** `supabase link --project-ref sntuuntgoyagccpvtpvf` och `supabase db push`.
   Sätt sedan gruppkoden i SQL Editor (skriv den med gemener, appen gör om det användaren skriver till gemener):
   `insert into app_config(key,value) values ('group_code_hash', extensions.crypt('ER-KOD', extensions.gen_salt('bf'))) on conflict (key) do update set value = excluded.value;`
2. Project URL och publishable key står redan i `CONFIG` i `src/app.html`.
3. **Vercel:** importera GitHub-repot på vercel.com/new. Varje push till `main` publiceras automatiskt.
4. Appen ligger på https://hbg-parking.vercel.app. Skicka länken + gruppkoden i Teams-chatten "Parkering Helsingborg".
   Tips: "Lägg till på hemskärmen" i mobilen så blir det som en app.

## Notis till Claes (Teams)
- Kl 18 svensk tid (utom fredag och lördag kväll) postas en sammanfattning i Teams-gruppchatten om något regnummer behöver bytas till imorgon.
- Är exakt samma bilar bokade imorgon som idag (och inget behöver bytas) postas i stället en kort bekräftelse: "samma bilar står kvar".
- Bokningar som görs efter kl 18 för imorgon, eller för idag, postas direkt (hela dagens lista, om bokningen ändrat den).
- När Claes tryckt **Klart, jag har ändrat** postas en bekräftelse i samma chatt (vilken plats, gammalt → nytt regnummer, vem som står där). Migration `20261124080000_teams_bekraftelse.sql`.
- Byggt med `pg_cron` + `pg_net` i databasen (migration `20261116180000_teams_notis.sql`).
- Webhook-länken från Teams Workflows ligger i Supabase Vault som `teams_webhook_url`, inte i git:
  `select vault.create_secret('<länk>', 'teams_webhook_url', 'Teams-notis ParkeringsApp');`
  Byta länk: `select vault.update_secret((select id from vault.secrets where name='teams_webhook_url'), '<ny länk>');`
- Testa: `select park_post_teams('Test från ParkeringsApp', array['Det här är en testnotis.']);`
- Skicka kvällens sammanfattning direkt: `select park_notify_changes(true);`

## Synk mot garageportalen (Giantleap) – skarpt läge sedan 2026-12-18
Edge Function `supabase/functions/garage-sync` loggar in i https://helsingborg-permit.giantleap.no
och jämför avtalens regnummerlistor med appens plan. Skarpt läge (`app_config.garage_sync_mode = 'live'` och secret `GIANTLEAP_ALLOW_WRITE=true`, båda satta 2026-12-18):
kl 18:05 och vid sena bokningar byts regnummer direkt i portalen och en Klart-bekräftelse postas i Teams.
Då skickas inte längre "byt X → Y"-listorna till Claes. Tillbaka till manuellt: sätt `garage_sync_mode` till `dry`.
Migration `20261218130000_garagesynk_skarpt.sql`.
Migration `20261216190000_garageportal_synk.sql`.

- **18:05** (slot `evening`, imorgon): postar i Teams vad som *skulle* ändras ("torrkörning, inget ändrat").
- **06:00 mån–fre** (slot `morning`, idag): kontrollerar att portalen stämmer med dagens plan. Postar bara vid avvikelse.
- Fel (inloggning, ändrat API, CAPTCHA) postas alltid i Teams. Varje körning loggas i `garage_sync_log`.
- Skyddsräcken: bara avtal i vitlistan `GIANTLEAP_AGREEMENTS`, aldrig tom lista, aldrig fler än `maxPlateNumbers`, bara giltiga regnummer, läser tillbaka efter sparning.
- Av/på: `update app_config set value = 'off' where key = 'garage_sync_mode';` (`dry` = torrkörning).

### Uppsatt 2026-12-16 (via Supabase-kopplingen i Claude, ingen terminal)
- Migrationerna är körda och `garage-sync` är deployad (utan JWT-krav, funktionen kollar själv nyckeln).
- Nyckeln (`garage_sync_secret`) och URL:en (`garage_sync_url`) ligger i Vault. Funktionen läser nyckeln därifrån.
- Vitlistan med de två avtalen ligger i koden (`DEFAULT_AGREEMENTS`). `GIANTLEAP_AGREEMENTS` kan överstyra.
- Inloggningen läggs in i dashboarden under Edge Functions → Secrets: `GIANTLEAP_USER` och `GIANTLEAP_PASSWORD`.
- Läsa avtalen utan terminal (bara läsning):
```sql
select net.http_post(url := (select decrypted_secret from vault.decrypted_secrets where name = 'garage_sync_url'),
  body := '{"slot":"inspect"}'::jsonb,
  headers := jsonb_build_object('Content-Type','application/json','x-sync-secret',
             (select decrypted_secret from vault.decrypted_secrets where name = 'garage_sync_secret')),
  timeout_milliseconds := 60000);
-- svaret: select status_code, content from net._http_response order by id desc limit 1;
```
- Koppla tillstånden: `update permits set giantleap_agreement = '<avtals-id>' where id in (...);`

Portalens API är odokumenterat (läst ur portalens egen JavaScript) och kan ändras utan förvarning. Då kommer en felnotis i Teams och Claes byter som vanligt.
