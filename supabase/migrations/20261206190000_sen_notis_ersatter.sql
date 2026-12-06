-- Sen bokning som flyttar en bil till ett annat tillstånd (2026-12-06).
--
-- Exempel söndag 6/12: kl 18 föreslogs "Tillstånd 1: LJS 37X → JCS 70X". Strax efter bokade
-- personen med LJS 37X (som redan står på tillstånd 1). Då ska LJS 37X stå kvar och JCS 70X
-- i stället in på tillstånd 2. Sen-notisen visade bara den nya raden för tillstånd 2, så det
-- såg ut som att båda tillstånden skulle bytas till samma bil.
--
-- Nu skriver sen-notisen även ut tillstånd som INTE längre ska bytas ("byt inte, X står kvar")
-- och att listan ersätter tidigare byten för dagen.

create or replace function park_booking_notify() returns trigger
language plpgsql security definer set search_path = public, extensions as $$
declare late boolean; before_lines text[]; after_lines text[]; keep_lines text[];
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

  -- Tillstånd som skulle bytas före bokningen men nu ska lämnas orörda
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
