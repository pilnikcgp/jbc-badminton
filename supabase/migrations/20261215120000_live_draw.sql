-- Živé losování týmů (zadání ZADANI-LOSOVANI.md)
--
-- 1. úklid předchozího návrhu (draw_teams / draw_pairs / draw_category), pokud proběhl
-- 2. editions.winning_date_option_id, registrations.is_substitute
-- 3. tabulky admins, draws, draw_pots, draw_picks (RLS, bez přístupu z webu)
-- 4. neveřejné schéma private: konstanty, výběr účastníků, algoritmus, přehled
-- 5. funkce pro admina: draw_overview(), preview_draw(), start_draw(); server_now()
-- 6. veřejný pohled draw_public (jen jména, tahy až ve chvíli odhalení)
--
-- Předpoklad: proběhly migrace 20261117120000_date_poll.sql a 20261201120000_date_poll_voters.sql.

-- ---------------------------------------------------------------------------
-- 1. Úklid předchozího návrhu losování
-- ---------------------------------------------------------------------------

drop function if exists public.draw_teams(int, text[], boolean, bigint);
drop table if exists public.draw_pairs;
alter table public.registrations drop column if exists draw_category;

-- ---------------------------------------------------------------------------
-- 2. Vítězný termín a náhradník
-- ---------------------------------------------------------------------------

alter table public.editions
  add column winning_date_option_id bigint references public.date_options (id) on delete set null;

comment on column public.editions.winning_date_option_id is
  'Vítězný termín ankety (nastavuje organizátor ručně). Losují se jen ti, kdo v něm můžou.';

alter table public.registrations
  add column is_substitute boolean not null default false;

comment on column public.registrations.is_substitute is
  'Náhradník: do losování nejde (nastavuje organizátor ručně). Web ho nastavit nemůže.';

-- ---------------------------------------------------------------------------
-- 3. Tabulky losování
-- ---------------------------------------------------------------------------

create table public.admins (
  user_id    uuid primary key references auth.users (id) on delete cascade,
  created_at timestamptz not null default now()
);

comment on table public.admins is 'Kdo smí losovat. Zakládá organizátor ručně v Supabase.';

create table public.draws (
  id          bigint generated always as identity primary key,
  edition_id  bigint not null unique references public.editions (id) on delete cascade,
  started_at  timestamptz not null default now(),
  started_by  uuid references auth.users (id) on delete set null
);

comment on table public.draws is 'Ostré losování: nejvýš jedno na ročník. Zapisuje jen start_draw().';

create table public.draw_pots (
  draw_id         bigint not null references public.draws (id) on delete cascade,
  registration_id bigint not null references public.registrations (id) on delete cascade,
  pot             text   not null check (pot in ('A', 'B')),
  primary key (draw_id, registration_id)
);

create table public.draw_picks (
  draw_id           bigint not null references public.draws (id) on delete cascade,
  round             int    not null check (round >= 1),
  registration_a_id bigint not null references public.registrations (id) on delete cascade,
  registration_b_id bigint not null references public.registrations (id) on delete cascade,
  candidates        bigint[] not null,
  primary key (draw_id, round),
  unique (draw_id, registration_a_id),
  unique (draw_id, registration_b_id)
);

comment on column public.draw_picks.candidates is
  'Přípustní kandidáti z koše B v okamžiku tahu (včetně vylosovaného). NEVEŘEJNÉ.';

alter table public.admins     enable row level security;
alter table public.draws      enable row level security;
alter table public.draw_pots  enable row level security;
alter table public.draw_picks enable row level security;
revoke all on public.admins, public.draws, public.draw_pots, public.draw_picks from anon, authenticated;

-- ---------------------------------------------------------------------------
-- 4. Neveřejné schéma private
-- ---------------------------------------------------------------------------

create schema if not exists private;
revoke all on schema private from public, anon, authenticated;

-- Konstanty pravidel (měnit jen tady).
-- Chráněné hráčky hrají vždy s mužem; začátečníci = pro pravidlo „co nejméně
-- týmů dvou začátečníků“.
create function private.protected_levels() returns public.skill_level[]
language sql immutable as $$ select array['none', 'beginner']::public.skill_level[] $$;

create function private.beginner_levels() returns public.skill_level[]
language sql immutable as $$ select array['none', 'beginner']::public.skill_level[] $$;

create function private.level_rank(l public.skill_level) returns int
language sql immutable as $$
  select case l when 'none' then 0 when 'beginner' then 1
                when 'intermediate' then 2 when 'advanced' then 3 end
$$;

create function private.current_edition_id() returns bigint
language sql stable set search_path = '' as $$
  select e.id from public.editions e order by e.year desc limit 1
$$;

create function private.is_admin() returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.admins a where a.user_id = auth.uid())
$$;

-- Všechny přihlášky ročníku a jejich stav pro los: reason NULL = losuje se.
create function private.draw_candidates(p_edition_id bigint)
returns table (
  registration_id bigint,
  full_name       text,
  gender          public.gender,
  skill_level     public.skill_level,
  reason          text
)
language sql stable set search_path = '' as $$
  select r.id, r.full_name, r.gender, r.skill_level,
         case
           when r.is_substitute then 'náhradník'
           when e.winning_date_option_id is null then 'není vítězný termín'
           when not exists (select 1 from public.date_votes x where x.registration_id = r.id) then 'nehlasoval/a'
           when v.answer is null or v.answer = 'no' then 'nemůže ve vítězný termín'
         end
  from public.registrations r
  join public.editions e on e.id = r.edition_id
  left join public.date_votes v
    on v.registration_id = r.id and v.option_id = e.winning_date_option_id
  where r.edition_id = p_edition_id
$$;

-- Jádro losu. Nic neukládá. Vrací jsonb:
--   {code, message, ...} a při code = 'ok' i pot_a, pot_b (id), picks
--   [{round, a, b, candidates}], min_beginner_pairs, počty.
-- Kódy: ok | already_drawn | registration_open | no_winning_date | odd_count |
--       missing_data | no_valid_draw
create function private.draw_compute(p_edition_id bigint)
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
      id bigint, gender public.gender, lvl public.skill_level
    ) on commit drop;
  else
    truncate _draw_people;
  end if;
  insert into _draw_people
  select c.registration_id, c.gender, c.skill_level
  from private.draw_candidates(e.id) c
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

  -- koš A: muži + K nejzkušenějších nechráněných hráček (shoda = náhoda),
  -- pak náhodné pořadí tahů
  select array_agg(id order by rnd), array_agg(gender = 'male' order by rnd),
         array_agg(lvl = any (private.beginner_levels()) order by rnd)
  into a_ids, a_man, a_beg
  from (
    select id, gender, lvl, random() as rnd from _draw_people where gender = 'male'
    union all
    select id, gender, lvl, random() from (
      select id, gender, lvl from _draw_people
      where gender = 'female' and not (lvl = any (private.protected_levels()))
      order by private.level_rank(lvl) desc, random()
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
create function private.draw_overview(p_edition_id bigint default null)
returns jsonb
language plpgsql volatile set search_path = '' as $$
declare
  v_edition bigint := coalesce(p_edition_id, private.current_edition_id());
  e         public.editions;
  v_check   jsonb;
  v_k       int;
  v_cut     int;
  v_tie     boolean;
begin
  select * into e from public.editions where id = v_edition;
  v_check := private.draw_compute(v_edition);

  -- koš A: kdo je v něm jistě a o koho se při shodě úrovně losuje
  select (count(*) filter (where gender = 'female') - count(*) filter (where gender = 'male')) / 2
  into v_k
  from private.draw_candidates(v_edition) where reason is null;

  select private.level_rank(skill_level) into v_cut
  from private.draw_candidates(v_edition)
  where reason is null and gender = 'female' and not (skill_level = any (private.protected_levels()))
  order by private.level_rank(skill_level) desc
  offset greatest(v_k, 1) - 1 limit 1;

  -- shoda na hranici: hráček s úrovní ≥ hranice je víc než míst v koši A
  select count(*) > v_k into v_tie
  from private.draw_candidates(v_edition)
  where reason is null and gender = 'female' and not (skill_level = any (private.protected_levels()))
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
      from private.draw_candidates(v_edition) where reason is null),
    'participants', (
      select coalesce(jsonb_agg(jsonb_build_object(
               'name', full_name, 'gender', gender, 'level', skill_level,
               'protected', gender = 'female' and skill_level = any (private.protected_levels()),
               'pot', case
                        when gender = 'male' then 'A'
                        when skill_level = any (private.protected_levels()) or v_k <= 0 then 'B'
                        when private.level_rank(skill_level) > v_cut then 'A'
                        when private.level_rank(skill_level) = v_cut and v_tie then 'A/B (los)'
                        when private.level_rank(skill_level) = v_cut then 'A'
                        else 'B' end)
             order by gender, private.level_rank(skill_level) desc, full_name), '[]')
      from private.draw_candidates(v_edition) where reason is null),
    'excluded', (
      select coalesce(jsonb_agg(jsonb_build_object('name', full_name, 'reason', reason)
                                order by reason, full_name), '[]')
      from private.draw_candidates(v_edition) where reason is not null)
  );
end;
$$;

revoke all on all functions in schema private from public, anon, authenticated;

-- ---------------------------------------------------------------------------
-- 5. Funkce pro admina a čas serveru
-- ---------------------------------------------------------------------------

create function public.draw_overview()
returns jsonb
language plpgsql security definer set search_path = '' as $$
begin
  if not private.is_admin() then
    return jsonb_build_object('code', 'not_admin', 'message', 'Nejste přihlášený jako organizátor.');
  end if;
  return jsonb_build_object('code', 'ok') || private.draw_overview();
end;
$$;

-- Zkušební los: stejný algoritmus, nic neukládá, vrací i jména.
create function public.preview_draw()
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

-- Ostré losování: jednou za ročník, nejde vzít zpět.
create function public.start_draw()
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

  insert into public.draw_picks (draw_id, round, registration_a_id, registration_b_id, candidates)
  select v_draw, (p ->> 'round')::int, (p ->> 'a')::bigint, (p ->> 'b')::bigint,
         array(select jsonb_array_elements_text(p -> 'candidates')::bigint)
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

create function public.server_now()
returns timestamptz
language sql stable as $$ select now() $$;

revoke all on function public.draw_overview() from public, anon;
revoke all on function public.preview_draw()  from public, anon;
revoke all on function public.start_draw()    from public, anon;
grant execute on function public.draw_overview() to authenticated;
grant execute on function public.preview_draw()  to authenticated;
grant execute on function public.start_draw()    to authenticated;

revoke all on function public.server_now() from public;
grant execute on function public.server_now() to anon, authenticated;

-- ---------------------------------------------------------------------------
-- 6. Veřejný pohled
-- ---------------------------------------------------------------------------
-- Jeden řádek pro aktuální ročník, jen pokud ostré losování existuje.
-- Časování animace je JEN tady; frontend ho čte z pohledu.
-- Tah: jméno z koše A je vidět od začátku tahu, jméno z B od začátku točení
-- válce B. Úrovně, pohlaví, e-maily, chráněné hráčky ani candidates tu nejsou.

create view public.draw_public as
with t as (
  select 3000 as countdown_ms, 2600 as spin_a_ms, 1100 as gap_ms,
         3000 as spin_b_ms, 900 as fly_ms, 2600 as hold_ms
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

comment on view public.draw_public is
  'Živé losování pro web: koše, náhradníci a tahy odhalené k now(). Jen jména. '
  'Záměrně běží s právy vlastníka: NEPŘEPÍNAT na security_invoker (anonym nesmí číst tabulky losování).';

grant select on public.draw_public to anon, authenticated;
