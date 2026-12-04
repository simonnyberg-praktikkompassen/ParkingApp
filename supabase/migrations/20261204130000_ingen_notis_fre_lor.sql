-- Kvällsnotisen kl 18 skickas inte fredag och lördag kväll (Simon, 2026-12-04).
-- Sena bokningar postas fortfarande direkt. park_notify_changes(true) skickar alltid.

create or replace function park_notify_changes(p_force boolean default false) returns int
language plpgsql security definer set search_path = public, extensions as $$
declare d date := park_today() + 1; lines text[]; n int; cars_today text[]; cars_tomorrow text[];
begin
  if not p_force then
    if extract(hour from now() at time zone 'Europe/Stockholm') <> 18 then return 0; end if;
    -- Ingen kvällsnotis fredag (5) och lördag (6) kväll
    if extract(isodow from park_today()) in (5, 6) then return 0; end if;
    if exists (select 1 from notifications_log where day = park_today() and body like 'Parkering imorgon%') then return 0; end if;
  end if;

  select coalesce(array_agg(format('**%s:** byt %s → %s (%s)', permit, park_fmt_plate(from_plate), park_fmt_plate(to_plate), member)), '{}'), count(*)
    into lines, n
    from park_pending_changes(d);

  if n > 0 then
    perform park_post_teams(
      format('Parkering imorgon %s: %s regnummer att byta', park_fmt_day(d), n),
      lines || array['Tryck **Klart** i appen när det är ändrat i parkeringssystemet.']);
    return n;
  end if;

  -- Inget att byta: är det exakt samma bilar imorgon som idag? Skicka då en kort bekräftelse.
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
