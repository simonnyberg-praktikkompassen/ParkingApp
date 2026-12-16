-- Ny bil hamnar i första hand på ett tomt tillstånd (Simon, 2026-12-16).
--
-- Tidigare fick en bil som inte låg registrerad det lediga tillståndet med lägst nummer.
-- Exempel 17/12: JCS 70X föreslogs ersätta GFF 31B på tillstånd 1 fast tillstånd 3 var tomt.
-- Nu väljs tomma tillstånd först (sedan lägst nummer), så att inga regnummer byts i onödan.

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
    select p.id into pid from permits p where not (p.id = any(used)) order by (p.current_plate is not null), p.id limit 1;
    if pid is not null then used := used || pid; end if;
    booking_id := r.id; to_plate := r.plate; member_name := r.name;
    permit_no := pid; permit_name := null; from_plate := null;
    if pid is not null then
      select p.name, p.current_plate into permit_name, from_plate from permits p where p.id = pid;
    end if;
    return next;
  end loop;
end $$;
