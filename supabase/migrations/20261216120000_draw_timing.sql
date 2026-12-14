-- Časování animace losování v samostatném pohledu
--
-- Zkušební losování (admin) potřebuje časování dřív, než existuje ostré
-- losování a tedy i řádek v draw_public. Konstanty jsou proto jen tady;
-- draw_public i frontend je čtou z tohoto pohledu.
--
-- Předpoklad: proběhla migrace 20261215120000_live_draw.sql.

create view public.draw_timing as
select 3000 as countdown_ms,   -- odpočet 3–2–1
       2600 as spin_a_ms,      -- válec A
       1100 as gap_ms,         -- pauza mezi válci
       3000 as spin_b_ms,      -- válec B
        900 as fly_ms,         -- přelet pixelů do týmové karty
       2600 as hold_ms;        -- výdrž vylosovaného týmu

comment on view public.draw_timing is
  'Časování animace losování (ms). Jediné místo, kde se mění; čte ho draw_public i web.';

grant select on public.draw_timing to anon, authenticated;

-- draw_public beze změny sloupců, jen bere časování z draw_timing
create or replace view public.draw_public as
with t as (
  select * from public.draw_timing
),
d as (
  select dr.id, dr.edition_id, dr.started_at
  from public.draws dr
  where dr.edition_id = (select e.id from public.editions e order by e.year desc limit 1)
)
select
  d.started_at,
  t.countdown_ms, t.spin_a_ms, t.gap_ms, t.spin_b_ms, t.fly_ms, t.hold_ms,
  (t.spin_a_ms + t.gap_ms + t.spin_b_ms + t.fly_ms + t.hold_ms) as pick_ms,
  (select count(*)::int from public.draw_picks p where p.draw_id = d.id) as team_count,
  (select coalesce(jsonb_agg(r.full_name order by r.full_name), '[]')
     from public.draw_pots dp join public.registrations r on r.id = dp.registration_id
    where dp.draw_id = d.id and dp.pot = 'A') as pot_a,
  (select coalesce(jsonb_agg(r.full_name order by r.full_name), '[]')
     from public.draw_pots dp join public.registrations r on r.id = dp.registration_id
    where dp.draw_id = d.id and dp.pot = 'B') as pot_b,
  (select coalesce(jsonb_agg(r.full_name order by r.full_name), '[]')
     from public.registrations r
    where r.edition_id = d.edition_id and r.is_substitute) as substitutes,
  (select coalesce(jsonb_agg(jsonb_build_object(
            'round', p.round,
            'a', ra.full_name,
            'b', case when d.started_at + make_interval(secs => (t.countdown_ms
                         + (p.round - 1) * (t.spin_a_ms + t.gap_ms + t.spin_b_ms + t.fly_ms + t.hold_ms)
                         + t.spin_a_ms + t.gap_ms) / 1000.0) <= now()
                      then rb.full_name end)
          order by p.round), '[]')
     from public.draw_picks p
     join public.registrations ra on ra.id = p.registration_a_id
     join public.registrations rb on rb.id = p.registration_b_id
    where p.draw_id = d.id
      and d.started_at + make_interval(secs => (t.countdown_ms
            + (p.round - 1) * (t.spin_a_ms + t.gap_ms + t.spin_b_ms + t.fly_ms + t.hold_ms)) / 1000.0) <= now()
  ) as picks
from d cross join t;
