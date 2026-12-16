-- Tredje parkeringsplatsen (Simon, 2026-12-10).
--
-- All logik (kapacitet per dag, park_day_plan, kvällsnotisen kl 18, sen-notisen och Klart-
-- bekräftelsen) räknar på raderna i permits, så det räcker att lägga till ett tillstånd.
-- Inget regnummer ligger registrerat på det nya tillståndet ännu: första gången någon får
-- tillstånd 3 visar notisen "Tillstånd 3: byt – → ABC 123" och Claes registrerar bilen som vanligt.

insert into permits(id, name, current_plate) values (3, 'Tillstånd 3', null)
on conflict (id) do nothing;
