-- Synk av regnummer till garageportalen (Giantleap, helsingborg-permit.giantleap.no).
--
-- Edge Function `garage-sync` loggar in i portalen, läser avtalens regnummerlistor och jämför
-- med det appen räknat ut. STANDARD ÄR TORRKÖRNING: inget skrivs till portalen.
-- Skrivning kräver BÅDE app_config.garage_sync_mode = 'live' OCH secret GIANTLEAP_ALLOW_WRITE=true.
--
-- Körs av pg_cron:
--   kl 18:05 svensk tid  (slot 'evening'): imorgon. Torrkörning: "så här skulle listan bli".
--   kl 06:00 svensk tid mån–fre (slot 'morning'): idag. Kontroll: stämmer portalen med dagens plan?
-- Behöver två saker i Vault (inte i git):
--   select vault.create_secret('https://sntuuntgoyagccpvtpvf.supabase.co/functions/v1/garage-sync', 'garage_sync_url', 'Garage-synk URL');
--   select vault.create_secret('<samma som GARAGE_SYNC_SECRET>', 'garage_sync_secret', 'Garage-synk nyckel');

-- Vilket avtal i portalen varje tillstånd hör till (sätts när vi vet hur de två avtalen är fördelade)
alter table permits add column if not exists giantleap_agreement text;

insert into app_config(key, value) values ('garage_sync_mode', 'dry')   -- off | dry | live
on conflict (key) do nothing;

create table if not exists garage_sync_log (
  id         bigserial primary key,
  ran_at     timestamptz not null default now(),
  slot       text not null,
  day        date,
  agreement  text,
  mode       text not null,
  portal     text[],          -- regnummer i portalen före
  wanted     text[],          -- regnummer enligt appen
  action     text not null,   -- ok | would_change | changed | mismatch | error | skipped
  message    text
);
alter table garage_sync_log enable row level security;

-- Önskad regnummerlista per avtal för en dag.
-- Tillstånd med bokning får den bokade bilen (park_day_plan), övriga behåller det som står i systemet.
create or replace function park_garage_wanted(p_day date)
returns table(agreement text, plates text[], permit_names text[])
language sql stable security definer set search_path = public as $$
  with plan as (
    select x.permit_no, x.to_plate from park_day_plan(p_day) x where x.permit_no is not null
  ), per as (
    select p.id, p.name, p.giantleap_agreement, coalesce(pl.to_plate, p.current_plate) as plate
      from permits p left join plan pl on pl.permit_no = p.id
  )
  select per.giantleap_agreement,
         coalesce(array_agg(per.plate order by per.id) filter (where per.plate is not null), '{}'),
         array_agg(per.name order by per.id)
    from per
   where per.giantleap_agreement is not null
   group by per.giantleap_agreement
   order by per.giantleap_agreement
$$;

-- Efter en lyckad skrivning (bara live): appen uppdaterar "regnummer i systemet" som när Claes trycker Klart
create or replace function park_garage_applied(p_day date, p_agreement text) returns void
language sql security definer set search_path = public as $$
  update permits p set current_plate = x.to_plate, updated_at = now(), updated_by = null
    from park_day_plan(p_day) x
   where x.permit_no = p.id and p.giantleap_agreement = p_agreement
     and x.to_plate is distinct from p.current_plate
$$;

-- Anropar Edge Function (från pg_cron). Kör bara vid rätt svensk timme, oavsett sommartid.
create or replace function park_garage_sync_call(p_slot text, p_force boolean default false) returns bigint
language plpgsql security definer set search_path = public, extensions as $$
declare url text; secret text; h int := extract(hour from now() at time zone 'Europe/Stockholm');
begin
  if not p_force then
    if p_slot = 'evening' and h <> 18 then return null; end if;
    if p_slot = 'morning' and (h <> 6 or extract(isodow from park_today()) in (6, 7)) then return null; end if;
  end if;
  if coalesce((select value from app_config where key = 'garage_sync_mode'), 'off') = 'off' then return null; end if;
  select decrypted_secret into url    from vault.decrypted_secrets where name = 'garage_sync_url';
  select decrypted_secret into secret from vault.decrypted_secrets where name = 'garage_sync_secret';
  if url is null or secret is null then
    raise notice 'garage_sync_url/garage_sync_secret saknas i Vault';
    return null;
  end if;
  return net.http_post(
    url     := url,
    body    := jsonb_build_object('slot', p_slot),
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-sync-secret', secret),
    timeout_milliseconds := 60000
  );
end $$;

revoke all on function park_garage_wanted(date)              from public, anon, authenticated;
revoke all on function park_garage_applied(date, text)        from public, anon, authenticated;
revoke all on function park_garage_sync_call(text, boolean)   from public, anon, authenticated;
grant execute on function park_garage_wanted(date)            to service_role;
grant execute on function park_garage_applied(date, text)     to service_role;
grant execute on function park_post_teams(text, text[])       to service_role;
grant select, insert on garage_sync_log                       to service_role;
grant usage, select on sequence garage_sync_log_id_seq        to service_role;
grant select on app_config                                    to service_role;
grant select on permits                                       to service_role;

-- 18:05 och 06:00 svensk tid (två UTC-tider var, funktionen väljer rätt timme)
select cron.unschedule('park-garage-sync-evening') where exists (select 1 from cron.job where jobname = 'park-garage-sync-evening');
select cron.unschedule('park-garage-sync-morning') where exists (select 1 from cron.job where jobname = 'park-garage-sync-morning');
select cron.schedule('park-garage-sync-evening', '5 16,17 * * *', $$select public.park_garage_sync_call('evening')$$);
select cron.schedule('park-garage-sync-morning', '0 4,5 * * *',   $$select public.park_garage_sync_call('morning')$$);
