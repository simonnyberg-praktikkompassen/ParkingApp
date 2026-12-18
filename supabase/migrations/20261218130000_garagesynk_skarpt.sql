-- Garagesynk i skarpt läge (Simon, 2026-12-18).
--  * Kl 18:05 byts regnummer i garageportalen automatiskt (garage_sync_mode = 'live').
--  * Sena bokningar (idag, eller imorgon efter kl 18) byts direkt i portalen.
--  * När något ändrats postas en bekräftelse i Teams i samma form som när Claes trycker Klart.
--  * I skarpt läge skickas inte längre "byt X → Y"-listorna till Claes (kl 18 och sena bokningar).
--    Går synken inte att starta (Vault saknas e.d.) skickas de som förut, så Claes kan byta manuellt.
--  * Tillbaka till manuellt: update app_config set value = 'dry' where key = 'garage_sync_mode';

-- Uppdaterar appens "regnummer i systemet" efter ett lyckat byte och returnerar raderna för Teams
drop function if exists park_garage_applied(date, text);
create or replace function park_garage_applied(p_day date, p_agreement text) returns text[]
language plpgsql security definer set search_path = public as $$
declare lines text[];
begin
  select coalesce(array_agg(format('**%s:** %s → %s (%s, %s)', x.permit_name, park_fmt_plate(x.from_plate), park_fmt_plate(x.to_plate),
                                   x.member_name, case when p_day = park_today() then 'idag' when p_day = park_today() + 1 then 'imorgon' else park_fmt_day(p_day) end)
                            order by x.permit_no), '{}')
    into lines
    from park_day_plan(p_day) x join permits p on p.id = x.permit_no
   where p.giantleap_agreement = p_agreement and x.to_plate is distinct from p.current_plate;

  update permits p set current_plate = x.to_plate, updated_at = now(), updated_by = null
    from park_day_plan(p_day) x
   where x.permit_no = p.id and p.giantleap_agreement = p_agreement
     and x.to_plate is distinct from p.current_plate;
  return lines;
end $$;
revoke all on function park_garage_applied(date, text) from public, anon, authenticated;
grant execute on function park_garage_applied(date, text) to service_role;

create or replace function park_garage_live() returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce((select value from app_config where key = 'garage_sync_mode'), 'off') = 'live'
$$;

-- Startar Edge Function. p_day skickas med för sena bokningar.
drop function if exists park_garage_sync_call(text, boolean);
create or replace function park_garage_sync_call(p_slot text, p_force boolean default false, p_day date default null) returns bigint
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
    body    := jsonb_build_object('slot', p_slot) || case when p_day is null then '{}'::jsonb else jsonb_build_object('day', p_day) end,
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-sync-secret', secret),
    timeout_milliseconds := 60000
  );
end $$;
revoke all on function park_garage_sync_call(text, boolean, date) from public, anon, authenticated;

-- Sen bokning: i skarpt läge byts det direkt i portalen i stället för att Claes får en lista
create or replace function park_booking_notify() returns trigger
language plpgsql security definer set search_path = public, extensions as $$
declare late boolean; before_lines text[]; after_lines text[]; keep_lines text[]; rid bigint;
begin
  late := new.day = park_today()
       or (new.day = park_today() + 1 and extract(hour from now() at time zone 'Europe/Stockholm') >= 18);
  if not late then return new; end if;

  if park_garage_live() then
    begin
      rid := park_garage_sync_call('late', true, new.day);
    exception when others then
      raise warning 'Garagesynk kunde inte startas: %', sqlerrm;
      rid := null;
    end;
    if rid is not null then return new; end if;   -- synken tar det, och postar i Teams
  end if;

  select coalesce(array_agg(format('**%s:** byt %s → %s (%s)', x.permit_name, park_fmt_plate(x.from_plate), park_fmt_plate(x.to_plate), x.member_name) order by x.permit_no), '{}')
    into before_lines
    from park_day_plan(new.day, new.id) x
   where x.permit_no is not null and x.to_plate is distinct from x.from_plate;
  select coalesce(array_agg(format('**%s:** byt %s → %s (%s)', x.permit_name, park_fmt_plate(x.from_plate), park_fmt_plate(x.to_plate), x.member_name) order by x.permit_no), '{}')
    into after_lines
    from park_day_plan(new.day) x
   where x.permit_no is not null and x.to_plate is distinct from x.from_plate;

  select coalesce(array_agg(format('**%s:** byt INTE, %s står kvar (%s)', a.permit_name, park_fmt_plate(a.to_plate), a.member_name) order by a.permit_no), '{}')
    into keep_lines
    from park_day_plan(new.day) a
   where a.permit_no is not null and a.to_plate = a.from_plate
     and exists (select 1 from park_day_plan(new.day, new.id) b
                  where b.permit_no = a.permit_no and b.to_plate is distinct from b.from_plate);

  if (cardinality(after_lines) > 0 or cardinality(keep_lines) > 0) and after_lines is distinct from before_lines then
    begin
      perform park_post_teams(
        format('Sen bokning %s %s', case when new.day = park_today() then 'idag' else 'imorgon' end, park_fmt_day(new.day)),
        case when cardinality(before_lines) > 0
             then array['Listan har ändrats och ersätter tidigare byten för dagen:']
             else '{}'::text[] end
        || keep_lines || after_lines
        || case when cardinality(after_lines) > 0
                then array['Tryck **Klart** i appen när det är ändrat i parkeringssystemet.']
                else '{}'::text[] end);
    exception when others then
      raise warning 'Teams-notis misslyckades: %', sqlerrm;
    end;
  end if;
  return new;
end $$;
revoke all on function park_booking_notify() from public, anon, authenticated;

-- Kvällsnotisen kl 18: i skarpt läge skickas inte "att byta"-listan (synken 18:05 byter och bekräftar)
create or replace function park_notify_changes(p_force boolean default false) returns int
language plpgsql security definer set search_path = public, extensions as $$
declare d date := park_today() + 1; lines text[]; n int; cars_today text[]; cars_tomorrow text[];
begin
  if not p_force then
    if extract(hour from now() at time zone 'Europe/Stockholm') <> 18 then return 0; end if;
    if extract(isodow from park_today()) in (5, 6) then return 0; end if;
    if exists (select 1 from notifications_log where day = park_today() and body like 'Parkering imorgon%') then return 0; end if;
  end if;

  select coalesce(array_agg(format('**%s:** byt %s → %s (%s)', permit, park_fmt_plate(from_plate), park_fmt_plate(to_plate), member)), '{}'), count(*)
    into lines, n
    from park_pending_changes(d);

  if n > 0 then
    if park_garage_live() and exists (select 1 from vault.decrypted_secrets where name = 'garage_sync_url') then
      return n;   -- byts automatiskt 18:05
    end if;
    perform park_post_teams(
      format('Parkering imorgon %s: %s regnummer att byta', park_fmt_day(d), n),
      lines || array['Tryck **Klart** i appen när det är ändrat i parkeringssystemet.']);
    return n;
  end if;

  select coalesce(array_agg(v.plate order by v.plate), '{}') into cars_today
    from bookings b join vehicles v on v.id = b.vehicle_id where b.day = park_today();
  select coalesce(array_agg(v.plate order by v.plate), '{}') into cars_tomorrow
    from bookings b join vehicles v on v.id = b.vehicle_id where b.day = d;

  if cardinality(cars_tomorrow) > 0 and cars_today = cars_tomorrow then
    select array_agg(format('%s (%s)', park_fmt_plate(v.plate), m.name) order by m.name) into lines
      from bookings b join vehicles v on v.id = b.vehicle_id join members m on m.id = b.member_id
     where b.day = d;
    perform park_post_teams(
      format('Parkering imorgon %s: samma bilar står kvar', park_fmt_day(d)),
      array[array_to_string(lines, ', ') || '. Inget behöver ändras i parkeringssystemet.']);
  end if;
  return 0;
end $$;
revoke all on function park_notify_changes(boolean) from public, anon, authenticated;

-- Cron-jobben anropar den nya signaturen
select cron.unschedule('park-garage-sync-evening') where exists (select 1 from cron.job where jobname = 'park-garage-sync-evening');
select cron.unschedule('park-garage-sync-morning') where exists (select 1 from cron.job where jobname = 'park-garage-sync-morning');
select cron.schedule('park-garage-sync-evening', '5 16,17 * * *', $$select public.park_garage_sync_call('evening')$$);
select cron.schedule('park-garage-sync-morning', '0 4,5 * * *',   $$select public.park_garage_sync_call('morning')$$);

update app_config set value = 'live' where key = 'garage_sync_mode';
