-- Rozdělení vylosovaných týmů do dvou skupin (součást živé show)
--
-- 1. draw_picks.group_no (1 | 2)
-- 2. draw_compute(): po tazích rozdělí týmy do dvou skupin – ženské týmy
--    rovnoměrně, pak co nejmenší rozdíl průměrné síly (součet úrovní obou
--    hráčů); mezi stejně dobrými rozděleními rozhoduje náhoda
-- 3. start_draw() skupiny ukládá, preview_draw() je vrací
-- 4. draw_timing: časování fáze skupin; draw_public: skupina týmu je vidět
--    až ve chvíli, kdy ji animace odhalí
--
-- Předpoklad: proběhly migrace 20261216120000_draw_timing.sql a 20261217120000_draw_pot.sql.

alter table public.draw_picks
  add column group_no smallint check (group_no in (1, 2));

comment on column public.draw_picks.group_no is 'Skupina týmu (1 nebo 2), určená při losování.';

create or replace function private.draw_compute(p_edition_id bigint)
returns jsonb
language plpgsql volatile set search_path = '' as $$
declare
  INF constant int := 1000000;
  e            public.editions;
  v_starts_at  timestamptz;
  v_men        int;
  v_women      int;
  v_protected  int;
  v_k          int;
  v_n          int;
  v_missing    text;
  a_ids  bigint[];  a_man boolean[]; a_beg boolean[];
  b_ids  bigint[];  b_prot boolean[]; b_beg boolean[];
  g      int[];
  pc     int[];
  v_full bigint;
  mask   bigint;
  bm    bigint;
  i      int;
  j      int;
  best   int;
  val    int;
  cand   bigint[];
  cand_j int[];
  pick_j int;
  picks  jsonb := '[]';
  a_rank int[];
  b_rank int[];
  t_str  int[] := '{}';
  t_fem  boolean[] := '{}';
  v_g1       int;
  v_tot_str  int;
  v_tot_fem  int;
  v_s        int;
  v_f        int;
  v_key      bigint;
  v_best_key bigint;
  v_best     bigint[];
  v_gmask    bigint;
  v_swap     boolean;
begin
  select * into e from public.editions where id = p_edition_id;
  if e.id is null then
    return jsonb_build_object('code', 'no_winning_date', 'message', 'Ročník neexistuje.');
  end if;

  if exists (select 1 from public.draws d where d.edition_id = e.id) then
    return jsonb_build_object('code', 'already_drawn', 'message', 'Ostré losování ročníku už proběhlo.');
  end if;

  if not (e.status in ('registration_closed', 'in_progress', 'finished')
          or (e.registration_closes_at is not null and e.registration_closes_at <= now())) then
    return jsonb_build_object('code', 'registration_open',
      'message', 'Registrace je ještě otevřená. Losovat jde až po její uzávěrce.');
  end if;

  select o.starts_at into v_starts_at
  from public.date_options o
  where o.id = e.winning_date_option_id and o.edition_id = e.id;
  if v_starts_at is null then
    return jsonb_build_object('code', 'no_winning_date',
      'message', 'Není nastavený vítězný termín (editions.winning_date_option_id).');
  end if;

  -- účastníci
  if to_regclass('pg_temp._draw_people') is null then
    create temp table _draw_people (
      id bigint, gender public.gender, lvl public.skill_level, pot text
    ) on commit drop;
  else
    truncate _draw_people;
  end if;
  insert into _draw_people
  select c.registration_id, c.gender, c.skill_level, r.draw_pot
  from private.draw_candidates(e.id) c
  join public.registrations r on r.id = c.registration_id
  where c.reason is null;

  select string_agg(r.full_name, ', ' order by r.full_name) into v_missing
  from _draw_people p join public.registrations r on r.id = p.id
  where p.lvl is null or p.gender is null;
  if v_missing is not null then
    return jsonb_build_object('code', 'missing_data',
      'message', format('Chybí úroveň nebo pohlaví: %s.', v_missing));
  end if;

  select count(*) filter (where gender = 'male'),
         count(*) filter (where gender = 'female'),
         count(*) filter (where gender = 'female' and lvl = any (private.protected_levels()))
  into v_men, v_women, v_protected
  from _draw_people;

  if (v_men + v_women) % 2 = 1 or v_men + v_women = 0 then
    return jsonb_build_object('code', 'odd_count',
      'message', format('Do losování jde %s lidí (hráčů %s, hráček %s), potřeba je sudý počet.',
                        v_men + v_women, v_men, v_women));
  end if;

  if v_women < v_men then
    return jsonb_build_object('code', 'no_valid_draw',
      'message', format('Hráček (%s) je méně než hráčů (%s); mužský tým pravidla nedovolují.', v_women, v_men));
  end if;

  if v_protected > v_men then
    return jsonb_build_object('code', 'no_valid_draw',
      'message', format('Chráněných hráček je %s, ale hráčů jen %s; každá chráněná hráčka musí hrát s mužem.',
                        v_protected, v_men));
  end if;

  v_k := (v_women - v_men) / 2;
  v_n := v_men + v_k;
  if v_n > 16 then
    return jsonb_build_object('code', 'no_valid_draw',
      'message', format('Týmů by bylo %s; algoritmus je stavěný nejvýš na 16.', v_n));
  end if;

  -- ruční zařazení do koše (registrations.draw_pot) musí jít s pravidly dohromady
  select string_agg(r.full_name, ', ' order by r.full_name) into v_missing
  from _draw_people p join public.registrations r on r.id = p.id
  where p.gender = 'male' and p.pot = 'B';
  if v_missing is not null then
    return jsonb_build_object('code', 'no_valid_draw',
      'message', format('Hráči jsou vždy v koši A; ruční zařazení do B zrušte: %s.', v_missing));
  end if;

  select string_agg(r.full_name, ', ' order by r.full_name) into v_missing
  from _draw_people p join public.registrations r on r.id = p.id
  where p.gender = 'female' and p.pot = 'A' and p.lvl = any (private.protected_levels());
  if v_missing is not null then
    return jsonb_build_object('code', 'no_valid_draw',
      'message', format('Chráněná hráčka nemůže být v koši A (hrála by v ženském týmu): %s.', v_missing));
  end if;

  if (select count(*) from _draw_people where gender = 'female' and pot = 'A') > v_k then
    return jsonb_build_object('code', 'no_valid_draw',
      'message', format('Ručně do koše A je zařazeno víc hráček (%s), než je v něm míst (%s).',
                        (select count(*) from _draw_people where gender = 'female' and pot = 'A'), v_k));
  end if;

  if (select count(*) from _draw_people
      where gender = 'female' and not (lvl = any (private.protected_levels())) and pot is distinct from 'B') < v_k then
    return jsonb_build_object('code', 'no_valid_draw',
      'message', 'Po ručním zařazení do koše B nezbývá dost nechráněných hráček pro koš A.');
  end if;

  if (select count(*) from _draw_people
      where gender = 'female' and not (lvl = any (private.protected_levels()))) - v_k < v_k then
    return jsonb_build_object('code', 'no_valid_draw', 'message', 'Nezbývá dost nechráněných hráček pro ženské týmy.');
  end if;

  -- koš A: muži + ručně zařazené hráčky + do počtu K nejzkušenější nechráněné
  -- (ne ručně do B; shoda úrovně = náhoda), pak náhodné pořadí tahů
  select array_agg(id order by rnd), array_agg(gender = 'male' order by rnd),
         array_agg(lvl = any (private.beginner_levels()) order by rnd),
         array_agg(private.level_rank(lvl) order by rnd)
  into a_ids, a_man, a_beg, a_rank
  from (
    select id, gender, lvl, random() as rnd from _draw_people where gender = 'male'
    union all
    select id, gender, lvl, random() from (
      select id, gender, lvl from _draw_people
      where gender = 'female' and not (lvl = any (private.protected_levels())) and pot is distinct from 'B'
      order by (pot = 'A') desc nulls last, private.level_rank(lvl) desc, random()
      limit v_k
    ) top_women
  ) a;

  -- koš B: ostatní hráčky
  select array_agg(id order by id), array_agg(lvl = any (private.protected_levels()) order by id),
         array_agg(lvl = any (private.beginner_levels()) order by id),
         array_agg(private.level_rank(lvl) order by id)
  into b_ids, b_prot, b_beg, b_rank
  from _draw_people
  where gender = 'female' and not (id = any (a_ids));

  if coalesce(cardinality(b_ids), 0) <> v_n then
    return jsonb_build_object('code', 'no_valid_draw', 'message', 'Koše nejsou stejně velké.');
  end if;

  -- g[mask+1] = nejmenší počet týmů dvou začátečníků pro zbylé hráče z A
  -- (tahy i+1..n, i = počet bitů v mask), když jsou z B už použité hráčky v mask
  v_full := (1::bigint << v_n) - 1;
  pc := array_fill(0, array[v_full::int + 1]);
  for m in 1..v_full::int loop
    pc[m + 1] := pc[(m >> 1) + 1] + (m & 1);
  end loop;
  g := array_fill(INF, array[v_full::int + 1]);
  g[(v_full + 1)::int] := 0;
  for m in reverse (v_full - 1)::int..0 loop
    i := pc[m + 1] + 1;
    best := INF;
    for j in 1..v_n loop
      bm := 1::bigint << (j - 1);
      if m & bm = 0 and (a_man[i] or not b_prot[j]) then
        val := g[((m | bm) + 1)::int];
        if val < INF then
          val := val + case when a_beg[i] and b_beg[j] then 1 else 0 end;
          if val < best then best := val; end if;
        end if;
      end if;
    end loop;
    g[m + 1] := best;
  end loop;

  if g[1] >= INF then
    return jsonb_build_object('code', 'no_valid_draw', 'message', 'Pro tyto účastníky platné rozlosování neexistuje.');
  end if;

  -- tahy: přípustní jsou kandidáti, se kterými zůstane celek na minimu
  mask := 0;
  for i in 1..v_n loop
    cand := '{}';
    cand_j := '{}';
    for j in 1..v_n loop
      bm := 1::bigint << (j - 1);
      if mask & bm = 0 and (a_man[i] or not b_prot[j])
         and g[((mask | bm) + 1)::int] < INF
         and g[((mask | bm) + 1)::int] + (case when a_beg[i] and b_beg[j] then 1 else 0 end) = g[(mask + 1)::int] then
        cand := cand || b_ids[j];
        cand_j := cand_j || j;
      end if;
    end loop;
    pick_j := cand_j[1 + floor(random() * cardinality(cand_j))::int];
    picks := picks || jsonb_build_object('round', i, 'a', a_ids[i], 'b', b_ids[pick_j], 'candidates', to_jsonb(cand));
    mask := mask | (1::bigint << (pick_j - 1));
    t_str := t_str || (a_rank[i] + b_rank[pick_j]);
    t_fem := t_fem || (not a_man[i]);
  end loop;

  -- skupiny: dvě co nejvyrovnanější. Napřed ženské týmy rovnoměrně, pak
  -- nejmenší rozdíl průměrné síly týmů (síla = součet úrovní obou hráčů).
  -- Mezi stejně dobrými rozděleními rozhoduje náhoda. Skupina 1 má
  -- při lichém počtu týmů o jeden tým méně.
  v_g1 := v_n / 2;
  select sum(x), count(*) filter (where y) into v_tot_str, v_tot_fem
  from unnest(t_str, t_fem) as u (x, y);
  v_best := '{}';
  for m in 0..v_full::int loop
    continue when pc[m + 1] <> v_g1;
    v_s := 0;
    v_f := 0;
    for i in 1..v_n loop
      if (m >> (i - 1)) & 1 = 1 then
        v_s := v_s + t_str[i];
        if t_fem[i] then v_f := v_f + 1; end if;
      end if;
    end loop;
    v_key := abs(v_f * v_n - v_tot_fem * v_g1)::bigint * 1000000
           + abs(v_s * (v_n - v_g1) - (v_tot_str - v_s) * v_g1);
    if v_best_key is null or v_key < v_best_key then
      v_best_key := v_key;
      v_best := array[m::bigint];
    elsif v_key = v_best_key then
      v_best := v_best || m::bigint;
    end if;
  end loop;
  v_gmask := v_best[1 + floor(random() * cardinality(v_best))::int];
  v_swap := v_n % 2 = 0 and random() < 0.5;
  for i in 1..v_n loop
    picks := jsonb_set(picks, array[(i - 1)::text, 'group'],
      to_jsonb(case when ((v_gmask >> (i - 1)) & 1 = 1) <> v_swap then 1 else 2 end));
  end loop;

  return jsonb_build_object(
    'code', 'ok',
    'message', 'Losování lze provést.',
    'edition_id', e.id,
    'winning_starts_at', v_starts_at,
    'men', v_men, 'women', v_women, 'protected', v_protected,
    'mixed_teams', v_men, 'female_teams', v_k,
    'min_beginner_pairs', g[1],
    'pot_a', to_jsonb(a_ids),
    'pot_b', to_jsonb(b_ids),
    'group_sizes', jsonb_build_array(v_g1, v_n - v_g1),
    'picks', picks
  );
end;
$$;

create or replace function public.preview_draw()
returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  r jsonb;
begin
  if not private.is_admin() then
    return jsonb_build_object('code', 'not_admin', 'message', 'Nejste přihlášený jako organizátor.');
  end if;
  r := private.draw_compute(private.current_edition_id());
  if r ->> 'code' <> 'ok' then
    return r;
  end if;
  return jsonb_build_object(
    'code', 'ok',
    'message', r ->> 'message',
    'pot_a', (select jsonb_agg(x.full_name order by x.full_name) from public.registrations x
              where x.id in (select jsonb_array_elements_text(r -> 'pot_a')::bigint)),
    'pot_b', (select jsonb_agg(x.full_name order by x.full_name) from public.registrations x
              where x.id in (select jsonb_array_elements_text(r -> 'pot_b')::bigint)),
    'picks', (select jsonb_agg(jsonb_build_object(
                'round', (p ->> 'round')::int,
                'group', (p ->> 'group')::int,
                'a', (select x.full_name from public.registrations x where x.id = (p ->> 'a')::bigint),
                'b', (select x.full_name from public.registrations x where x.id = (p ->> 'b')::bigint),
                'candidates', (select jsonb_agg(x.full_name order by x.full_name) from public.registrations x
                               where x.id in (select jsonb_array_elements_text(p -> 'candidates')::bigint)))
              order by (p ->> 'round')::int)
              from jsonb_array_elements(r -> 'picks') p),
    'min_beginner_pairs', r -> 'min_beginner_pairs'
  );
end;
$$;

create or replace function public.start_draw()
returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_edition bigint := private.current_edition_id();
  r         jsonb;
  v_draw    bigint;
  v_started timestamptz;
begin
  if not private.is_admin() then
    return jsonb_build_object('code', 'not_admin', 'message', 'Nejste přihlášený jako organizátor.');
  end if;

  -- dva současné pokusy: druhý počká a dostane already_drawn
  perform pg_advisory_xact_lock(hashtext('jbc_start_draw'), v_edition::int);

  r := private.draw_compute(v_edition);
  if r ->> 'code' <> 'ok' then
    return r;
  end if;

  insert into public.draws (edition_id, started_by)
  values (v_edition, auth.uid())
  returning id, started_at into v_draw, v_started;

  insert into public.draw_pots (draw_id, registration_id, pot)
  select v_draw, x::bigint, 'A' from jsonb_array_elements_text(r -> 'pot_a') x
  union all
  select v_draw, x::bigint, 'B' from jsonb_array_elements_text(r -> 'pot_b') x;

  insert into public.draw_picks (draw_id, round, registration_a_id, registration_b_id, candidates, group_no)
  select v_draw, (p ->> 'round')::int, (p ->> 'a')::bigint, (p ->> 'b')::bigint,
         array(select jsonb_array_elements_text(p -> 'candidates')::bigint), (p ->> 'group')::smallint
  from jsonb_array_elements(r -> 'picks') p;

  -- signál pro otevřené prohlížeče (obsah zprávy klient nepoužívá);
  -- když Realtime chybí, prohlížeče to zjistí pravidelnou kontrolou
  begin
    perform realtime.send(jsonb_build_object('event', 'draw_started'), 'draw_started', 'draw', false);
  exception when others then
    null;
  end;

  return jsonb_build_object('code', 'ok', 'message', 'Losování spuštěno.', 'started_at', v_started);
end;
$$;

revoke all on function private.draw_compute(bigint) from public, anon, authenticated;
revoke all on function public.preview_draw() from public, anon;
revoke all on function public.start_draw() from public, anon;
grant execute on function public.preview_draw() to authenticated;
grant execute on function public.start_draw() to authenticated;

-- ---------------------------------------------------------------------------
-- Časování a veřejný pohled
-- ---------------------------------------------------------------------------
-- Po posledním tahu: úvod skupin (group_intro_ms), pak po group_step_ms
-- postupně přiřazení týmů 1..n do skupin. Skupina týmu je ve draw_public
-- vidět až ve chvíli, kdy ji animace odhalí.

create or replace view public.draw_timing as
select 3000 as countdown_ms,   -- odpočet 3–2–1
       2600 as spin_a_ms,      -- válec A
       1100 as gap_ms,         -- pauza mezi válci
       3000 as spin_b_ms,      -- válec B
        900 as fly_ms,         -- přelet pixelů do týmové karty
       2600 as hold_ms,        -- výdrž vylosovaného týmu
       2000 as group_intro_ms, -- úvod losování skupin
       1500 as group_step_ms;  -- přiřazení jednoho týmu do skupiny

create or replace view public.draw_public as
with t as (
  select * from public.draw_timing
),
d as (
  select dr.id, dr.edition_id, dr.started_at,
         (select count(*)::int from public.draw_picks p where p.draw_id = dr.id) as n
  from public.draws dr
  where dr.edition_id = (select e.id from public.editions e order by e.year desc limit 1)
)
select
  d.started_at,
  t.countdown_ms, t.spin_a_ms, t.gap_ms, t.spin_b_ms, t.fly_ms, t.hold_ms,
  (t.spin_a_ms + t.gap_ms + t.spin_b_ms + t.fly_ms + t.hold_ms) as pick_ms,
  d.n as team_count,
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
                      then rb.full_name end,
            'group', case when d.started_at + make_interval(secs => (t.countdown_ms
                         + d.n * (t.spin_a_ms + t.gap_ms + t.spin_b_ms + t.fly_ms + t.hold_ms)
                         + t.group_intro_ms + (p.round - 1) * t.group_step_ms) / 1000.0) <= now()
                      then p.group_no end)
          order by p.round), '[]')
     from public.draw_picks p
     join public.registrations ra on ra.id = p.registration_a_id
     join public.registrations rb on rb.id = p.registration_b_id
    where p.draw_id = d.id
      and d.started_at + make_interval(secs => (t.countdown_ms
            + (p.round - 1) * (t.spin_a_ms + t.gap_ms + t.spin_b_ms + t.fly_ms + t.hold_ms)) / 1000.0) <= now()
  ) as picks,
  t.group_intro_ms,
  t.group_step_ms
from d cross join t;
