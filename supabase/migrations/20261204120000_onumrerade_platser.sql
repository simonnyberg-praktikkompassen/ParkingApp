-- Onumrerade platser + "samma bilar står kvar" i Teams.
--
-- 1) En bokning gäller "en plats" ur poolen, inte en viss plats. Kapaciteten räknas per dag
--    (antal bokningar < antal tillstånd). Vilket tillstånd i garagets system en bil hamnar på
--    räknas ut varje gång (park_day_plan): en bil som redan ligger registrerad på ett tillstånd
--    behåller det, övriga bilar får de övriga tillstånden i bokningsordning. Då behöver Claes
--    bara byta när en ny bil faktiskt ska in, oavsett vem som bokade först.
--    Befintliga bokningar migreras automatiskt: kolumnen permit_id tas bort och planen räknas
--    fram från regnumren, så ingen behöver göra något.
-- 2) Kl 18: om exakt samma bilar är bokade imorgon som idag (och inget behöver bytas) postas
--    en kort bekräftelse i stället för ingenting.

-- ---------------------------------------------------------------
-- Bokningar utan platsnummer
-- ---------------------------------------------------------------
drop trigger if exists park_booking_notify on bookings;
alter table bookings drop column if exists permit_id;   -- tar även bort unique (day, permit_id)
create index if not exists bookings_day_idx on bookings(day);

-- Vilket tillstånd varje bokning en dag hamnar på. p_exclude: räkna som om den bokningen inte fanns.
create or replace function park_day_plan(p_day date, p_exclude uuid default null)
returns table(booking_id uuid, permit_no int, permit_name text, from_plate text, to_plate text, member_name text)
language plpgsql stable security definer set search_path = public as $$
declare
  r record;
  pid int;
  used int[] := '{}';
  rest uuid[] := '{}';
begin
  -- 1) Bilar som redan ligger registrerade behåller sitt tillstånd
  for r in
    select bk.id, v.plate, m.name
      from bookings bk
      join vehicles v on v.id = bk.vehicle_id
      join members  m on m.id = bk.member_id
     where bk.day = p_day and bk.id is distinct from p_exclude
     order by bk.created_at, bk.id
  loop
    select p.id into pid from permits p
     where p.current_plate = r.plate and not (p.id = any(used))
     order by p.id limit 1;
    if pid is null then
      rest := rest || r.id;
    else
      used := used || pid;
      select r.id, p.id, p.name, p.current_plate, r.plate, r.name
        into booking_id, permit_no, permit_name, from_plate, to_plate, member_name
        from permits p where p.id = pid;
      return next;
    end if;
  end loop;

  -- 2) Övriga bilar i bokningsordning på de tillstånd som är kvar
  for r in
    select bk.id, v.plate, m.name
      from bookings bk
      join vehicles v on v.id = bk.vehicle_id
      join members  m on m.id = bk.member_id
     where bk.id = any(rest)
     order by bk.created_at, bk.id
  loop
    pid := null;
    select p.id into pid from permits p where not (p.id = any(used)) order by p.id limit 1;
    if pid is not null then used := used || pid; end if;
    booking_id := r.id; to_plate := r.plate; member_name := r.name;
    permit_no := pid; permit_name := null; from_plate := null;
    if pid is not null then
      select p.name, p.current_plate into permit_name, from_plate from permits p where p.id = pid;
    end if;
    return next;
  end loop;
end $$;

-- Lista över ändringar som behöver göras för en dag (används av notisen)
create or replace function park_pending_changes(p_day date default null) returns table(permit text, from_plate text, to_plate text, member text)
language sql stable security definer set search_path = public as $$
  select x.permit_name, x.from_plate, x.to_plate, x.member_name
    from park_day_plan(coalesce(p_day, park_today() + 1)) x
   where x.permit_no is not null and x.to_plate is distinct from x.from_plate
   order by x.permit_no
$$;

create or replace function park_state(p_code text) returns json
language plpgsql security definer set search_path = public, extensions as $$
begin
  perform park_check_code(p_code);
  return json_build_object(
    'today',    park_today(),
    'members',  coalesce((select json_agg(m order by m.name) from (select id, name, is_admin from members where active) m), '[]'),
    'vehicles', coalesce((select json_agg(v order by v.plate) from (select id, member_id, plate from vehicles) v), '[]'),
    'permits',  coalesce((select json_agg(p order by p.id) from (select id, name, current_plate, updated_at from permits) p), '[]'),
    'bookings', coalesce((select json_agg(b order by b.day, b.created_at, b.id) from (
                  select id, day, member_id, vehicle_id, created_at
                  from bookings where day between park_today() - 1 and park_today() + 7) b), '[]')
  );
end $$;

-- Först till kvarn: en plats ur poolen. Bokning går för idag och imorgon.
create or replace function park_book(p_code text, p_member uuid, p_vehicle uuid, p_day date) returns json
language plpgsql security definer set search_path = public, extensions as $$
declare new_id uuid;
begin
  perform park_check_code(p_code);
  if p_day < park_today() or p_day > park_today() + 1 then
    raise exception 'Du kan bara boka för idag eller imorgon';
  end if;
  if not exists (select 1 from vehicles where id = p_vehicle and member_id = p_member) then
    raise exception 'Bilen tillhör inte dig';
  end if;
  -- Lås så att två personer inte tar sista platsen samtidigt
  perform pg_advisory_xact_lock(hashtext('park_book_' || p_day::text));
  if exists (select 1 from bookings where day = p_day and member_id = p_member) then
    raise exception 'Du har redan en plats den dagen';
  end if;
  if (select count(*) from bookings where day = p_day) >= (select count(*) from permits) then
    raise exception 'Alla platser är redan bokade';
  end if;
  insert into bookings(day, member_id, vehicle_id)
    values (p_day, p_member, p_vehicle) returning id into new_id;
  return json_build_object('id', new_id);
end $$;

-- Claes bekräftar att han har bytt regnummer i parkeringssystemet (+ bekräftelse i Teams)
create or replace function park_mark_done(p_code text, p_member uuid, p_permit int, p_plate text) returns void
language plpgsql security definer set search_path = public, extensions as $$
declare
  new_plate text := park_norm_plate(p_plate);
  old_plate text;
  pname text;
  admin_name text;
  who text;
  d date;
begin
  perform park_check_code(p_code);
  select name into admin_name from members where id = p_member and is_admin;
  if admin_name is null then
    raise exception 'Bara administratören kan bekräfta ändringar';
  end if;

  select current_plate, name into old_plate, pname from permits where id = p_permit;
  update permits set current_plate = new_plate, updated_at = now(), updated_by = p_member
   where id = p_permit;

  if old_plate is distinct from new_plate then
    -- Vem som står där: närmaste bokning idag eller framåt med det regnumret
    select m.name, b.day into who, d
      from bookings b
      join vehicles v on v.id = b.vehicle_id
      join members  m on m.id = b.member_id
     where v.plate = new_plate and b.day >= park_today()
     order by b.day
     limit 1;

    begin
      perform park_post_teams(
        format('Klart: %s ändrat i parkeringssystemet', pname),
        array[
          format('**%s:** %s → %s%s', pname, park_fmt_plate(old_plate), park_fmt_plate(new_plate),
                 case when who is not null
                      then format(' (%s, %s)', who,
                                  case when d = park_today() then 'idag'
                                       when d = park_today() + 1 then 'imorgon'
                                       else park_fmt_day(d) end)
                      else '' end),
          format('Bekräftat av %s kl %s.', admin_name, to_char(now() at time zone 'Europe/Stockholm', 'HH24:MI'))
        ]);
    exception when others then
      -- Teams-fel får aldrig stoppa själva markeringen i appen
      raise warning 'Teams-bekräftelse misslyckades: %', sqlerrm;
    end;
  end if;
end $$;

-- ---------------------------------------------------------------
-- Teams: kvällens sammanfattning, nu med "samma bilar står kvar"
-- ---------------------------------------------------------------
create or replace function park_notify_changes(p_force boolean default false) returns int
language plpgsql security definer set search_path = public, extensions as $$
declare d date := park_today() + 1; lines text[]; n int; cars_today text[]; cars_tomorrow text[];
begin
  if not p_force then
    if extract(hour from now() at time zone 'Europe/Stockholm') <> 18 then return 0; end if;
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

-- Sen bokning (efter kl 18 för imorgon, eller för idag): posta direkt om något behöver bytas.
-- Eftersom en ny bokning kan flytta en annan bil till ett annat tillstånd postas hela dagens
-- lista, men bara om listan faktiskt ändrats av bokningen.
create or replace function park_booking_notify() returns trigger
language plpgsql security definer set search_path = public, extensions as $$
declare late boolean; before_lines text[]; after_lines text[];
begin
  late := new.day = park_today()
       or (new.day = park_today() + 1 and extract(hour from now() at time zone 'Europe/Stockholm') >= 18);
  if not late then return new; end if;

  select coalesce(array_agg(format('**%s:** byt %s → %s (%s)', x.permit_name, park_fmt_plate(x.from_plate), park_fmt_plate(x.to_plate), x.member_name) order by x.permit_no), '{}')
    into before_lines
    from park_day_plan(new.day, new.id) x
   where x.permit_no is not null and x.to_plate is distinct from x.from_plate;
  select coalesce(array_agg(format('**%s:** byt %s → %s (%s)', x.permit_name, park_fmt_plate(x.from_plate), park_fmt_plate(x.to_plate), x.member_name) order by x.permit_no), '{}')
    into after_lines
    from park_day_plan(new.day) x
   where x.permit_no is not null and x.to_plate is distinct from x.from_plate;

  if cardinality(after_lines) > 0 and after_lines is distinct from before_lines then
    begin
      perform park_post_teams(
        format('Sen bokning %s %s', case when new.day = park_today() then 'idag' else 'imorgon' end, park_fmt_day(new.day)),
        after_lines || array['Tryck **Klart** i appen när det är ändrat i parkeringssystemet.']);
    exception when others then
      raise warning 'Teams-notis misslyckades: %', sqlerrm;
    end;
  end if;
  return new;
end $$;

create trigger park_booking_notify after insert on bookings
  for each row execute function park_booking_notify();

revoke all on function park_day_plan(date, uuid)        from public, anon, authenticated;
revoke all on function park_pending_changes(date)       from public, anon, authenticated;
revoke all on function park_notify_changes(boolean)     from public, anon, authenticated;
revoke all on function park_booking_notify()            from public, anon, authenticated;
grant execute on function park_state(text)                      to anon;
grant execute on function park_book(text, uuid, uuid, date)     to anon;
grant execute on function park_mark_done(text, uuid, int, text) to anon;
