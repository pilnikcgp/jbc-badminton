-- Ruční zařazení hráček do koše A / B
--
-- registrations.draw_pot ('A' | 'B' | NULL) přebije automatický výběr do koše A
-- (K nejzkušenějších nechráněných hráček). Pravidla zůstávají: muži jsou vždy
-- v A, chráněná hráčka nesmí do A a ručně do A nesmí být víc hráček než míst.
-- Nastavuje organizátor ručně v SQL Editoru, web ho nevidí ani nemění.
--
-- Předpoklad: proběhla migrace 20261215120000_live_draw.sql.

alter table public.registrations
  add column draw_pot text check (draw_pot in ('A', 'B'));

comment on column public.registrations.draw_pot is
  'Ruční zařazení hráčky do koše pro losování (A / B). NULL = automaticky. NEVEŘEJNÉ.';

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
         array_agg(lvl = any (private.beginner_levels()) order by rnd)
  into a_ids, a_man, a_beg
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
         array_agg(lvl = any (private.beginner_levels()) order by id)
  into b_ids, b_prot, b_beg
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
    'picks', picks
  );
end;
$$;

-- Přehled pro admina i pro kontrolu v SQL Editoru (nic neukládá).
--   select private.draw_overview();

create or replace function private.draw_overview(p_edition_id bigint default null)
returns jsonb
language plpgsql volatile set search_path = '' as $$
declare
  v_edition bigint := coalesce(p_edition_id, private.current_edition_id());
  e         public.editions;
  v_check   jsonb;
  v_k       int;
  v_slots   int;
  v_cut     int;
  v_tie     boolean;
begin
  select * into e from public.editions where id = v_edition;
  v_check := private.draw_compute(v_edition);

  if to_regclass('pg_temp._ov_people') is null then
    create temp table _ov_people on commit drop as
    select c.*, r.draw_pot from private.draw_candidates(v_edition) c
    join public.registrations r on r.id = c.registration_id
    with no data;
  else
    truncate _ov_people;
  end if;
  insert into _ov_people
  select c.*, r.draw_pot from private.draw_candidates(v_edition) c
  join public.registrations r on r.id = c.registration_id;

  -- koš A: muži, ručně zařazené hráčky, pak nejzkušenější nechráněné do počtu K
  select (count(*) filter (where gender = 'female') - count(*) filter (where gender = 'male')) / 2
  into v_k
  from _ov_people where reason is null;

  v_slots := v_k - (select count(*) from _ov_people
                    where reason is null and gender = 'female' and draw_pot = 'A');

  select private.level_rank(skill_level) into v_cut
  from _ov_people
  where reason is null and gender = 'female' and draw_pot is null
    and not (skill_level = any (private.protected_levels()))
  order by private.level_rank(skill_level) desc
  offset greatest(v_slots, 1) - 1 limit 1;

  -- shoda na hranici: hráček s úrovní ≥ hranice je víc než volných míst
  select count(*) > v_slots into v_tie
  from _ov_people
  where reason is null and gender = 'female' and draw_pot is null
    and not (skill_level = any (private.protected_levels()))
    and private.level_rank(skill_level) >= v_cut;

  return jsonb_build_object(
    'year', e.year,
    'winning_date', (select o.starts_at from public.date_options o
                     where o.id = e.winning_date_option_id and o.edition_id = e.id),
    'registration_closed', e.status in ('registration_closed', 'in_progress', 'finished')
                           or (e.registration_closes_at is not null and e.registration_closes_at <= now()),
    'drawn_at', (select d.started_at from public.draws d where d.edition_id = e.id),
    'check', jsonb_build_object('code', v_check ->> 'code', 'message', v_check ->> 'message'),
    'min_beginner_pairs', v_check -> 'min_beginner_pairs',
    'counts', (
      select jsonb_build_object(
        'total', count(*),
        'men', count(*) filter (where gender = 'male'),
        'women', count(*) filter (where gender = 'female'),
        'protected', count(*) filter (where gender = 'female' and skill_level = any (private.protected_levels())),
        'mixed_teams', count(*) filter (where gender = 'male'),
        'female_teams', greatest(v_k, 0))
      from _ov_people where reason is null),
    'participants', (
      select coalesce(jsonb_agg(jsonb_build_object(
               'name', full_name, 'gender', gender, 'level', skill_level,
               'protected', gender = 'female' and skill_level = any (private.protected_levels()),
               'manual', draw_pot is not null,
               'pot', case
                        when gender = 'male' then 'A'
                        when draw_pot is not null then draw_pot
                        when skill_level = any (private.protected_levels()) or v_slots <= 0 then 'B'
                        when private.level_rank(skill_level) > v_cut then 'A'
                        when private.level_rank(skill_level) = v_cut and v_tie then 'A/B (los)'
                        when private.level_rank(skill_level) = v_cut then 'A'
                        else 'B' end)
             order by gender, private.level_rank(skill_level) desc, full_name), '[]')
      from _ov_people where reason is null),
    'excluded', (
      select coalesce(jsonb_agg(jsonb_build_object('name', full_name, 'reason', reason)
                                order by reason, full_name), '[]')
      from _ov_people where reason is not null)
  );
end;
$$;

revoke all on function private.draw_compute(bigint) from public, anon, authenticated;
revoke all on function private.draw_overview(bigint) from public, anon, authenticated;
