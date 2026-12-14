-- Losování párů
--
-- 1. registrations.draw_category: ruční zařazení do výkonnostní kategorie
--    A (pokročilejší) / B (začátečníci); NULL = automaticky podle úrovně
-- 2. tabulka draw_pairs: vylosované páry ročníku (NEVEŘEJNÉ, jen organizátoři)
-- 3. funkce draw_teams(): los spouští organizátor v SQL Editoru
--
-- Pravidla losu:
--   * hrají jen přihlášení, kteří u vítězného termínu zvolili „můžu“
--     (volitelně i „v nouzi“); organizátora lze vyřadit (náhradník)
--   * počet hráčů musí být sudý
--   * každý pár = jeden hráč z kategorie A + jeden z kategorie B
--   * co nejvíc smíšených párů: každý hráč méně početného pohlaví hraje
--     s hráčem druhého pohlaví, zbytek tvoří páry stejného pohlaví
--   * když je víc žen: ženy s nejnižší úrovní (nejnižší mezi losovanými
--     ženami) jsou vždy ve smíšeném páru, nikdy v čistě ženském
--
-- Anonym k ničemu z toho přístup nemá; funkci smí spustit jen vlastník
-- databáze (SQL Editor v Supabase).

-- ---------------------------------------------------------------------------
-- 1. Ruční kategorie
-- ---------------------------------------------------------------------------

alter table public.registrations
  add column draw_category text check (draw_category in ('A', 'B'));

comment on column public.registrations.draw_category is
  'Výkonnostní kategorie pro los: A = pokročilejší, B = začátečníci. NULL = '
  'draw_teams() zařadí automaticky podle skill_level. NEVEŘEJNÉ.';

-- ---------------------------------------------------------------------------
-- 2. Vylosované páry
-- ---------------------------------------------------------------------------

create table public.draw_pairs (
  edition_id        bigint not null references public.editions (id) on delete cascade,
  position          int    not null,
  registration_1_id bigint not null references public.registrations (id) on delete cascade,
  registration_2_id bigint not null references public.registrations (id) on delete cascade,
  created_at        timestamptz not null default now(),
  primary key (edition_id, position),
  check (registration_1_id <> registration_2_id)
);

comment on table public.draw_pairs is
  'Páry vylosované funkcí draw_teams(). Nové spuštění losu páry ročníku přepíše. NEVEŘEJNÉ.';

alter table public.draw_pairs enable row level security;
revoke all on public.draw_pairs from anon, authenticated;

-- ---------------------------------------------------------------------------
-- 3. Los
-- ---------------------------------------------------------------------------
-- Použití (SQL Editor):
--   select * from draw_teams(p_exclude_emails => array['organizator@example.com']);
-- Parametry:
--   p_year            ročník (výchozí: nejnovější)
--   p_exclude_emails  e-maily, kteří se losu neúčastní (náhradníci)
--   p_include_maybe   true = losují se i ti, kdo u termínu zvolili „v nouzi“
--   p_option_id       termín z date_options (výchozí: vítěz ankety = nejvíc
--                     „můžu“, pak nejvíc „v nouzi“, pak dřívější termín)

create function public.draw_teams(
  p_year           int     default null,
  p_exclude_emails text[]  default '{}',
  p_include_maybe  boolean default false,
  p_option_id      bigint  default null
)
returns table (
  par       int,
  hrac_1    text,
  kat_1     text,
  hrac_2    text,
  kat_2     text,
  typ_paru  text
)
language plpgsql
set search_path = ''
as $$
declare
  v_edition_id  bigint;
  v_option_id   bigint := p_option_id;
  v_starts_at   timestamptz;
  v_n           int;
  v_half        int;
  v_women       int;
  v_men         int;
  v_min_w_level int;
  -- méně a více početné pohlaví
  v_minor_ids   bigint[];
  v_major_ids   bigint[];
  v_cat         jsonb;   -- id → 'A' / 'B'
  v_protected   bigint[];
  v_used        bigint[];
  v_pairs       bigint[][] := '{}';
  v_found       bigint;
  v_rest_a      bigint[];
  v_rest_b      bigint[];
  v_ok          boolean := false;
  v_done        boolean := false;
  v_manual_a    int;
  v_a_minor     int;
  v_prot_b      int;
  v_attempt     int;
  m             bigint;
  w             bigint;
  i             int;
begin
  -- ročník
  select e.id into v_edition_id
  from public.editions e
  where p_year is null or e.year = p_year
  order by e.year desc
  limit 1;
  if v_edition_id is null then
    raise exception 'Ročník % neexistuje.', p_year;
  end if;

  -- termín: zadaný, jinak vítěz ankety
  if v_option_id is null then
    select o.id into v_option_id
    from public.date_options o
    left join public.date_votes v on v.option_id = o.id
    where o.edition_id = v_edition_id
    group by o.id, o.starts_at
    order by count(*) filter (where v.answer = 'yes') desc,
             count(*) filter (where v.answer = 'maybe') desc,
             o.starts_at
    limit 1;
  end if;
  select o.starts_at into v_starts_at
  from public.date_options o
  where o.id = v_option_id and o.edition_id = v_edition_id;
  if v_starts_at is null then
    raise exception 'Termín pro los nenalezen (ročník nemá termíny nebo p_option_id nepatří k ročníku).';
  end if;

  -- účastníci
  if to_regclass('pg_temp._draw_p') is not null then
    drop table pg_temp._draw_p;
  end if;
  create temp table _draw_p on commit drop as
  select r.id, r.full_name, r.gender, r.draw_category,
         case r.skill_level when 'none' then 0 when 'beginner' then 1
                            when 'intermediate' then 2 when 'advanced' then 3 end as lvl
  from public.registrations r
  join public.date_votes v on v.registration_id = r.id and v.option_id = v_option_id
  where r.edition_id = v_edition_id
    and (v.answer = 'yes' or (p_include_maybe and v.answer = 'maybe'))
    and not (lower(r.email) = any (select lower(btrim(x)) from unnest(p_exclude_emails) x));

  if exists (select 1 from unnest(p_exclude_emails) x
             where not exists (select 1 from public.registrations r
                               where r.edition_id = v_edition_id and lower(r.email) = lower(btrim(x)))) then
    raise exception 'Některý e-mail v p_exclude_emails mezi přihlášenými ročníku není: %', p_exclude_emails;
  end if;

  if exists (select 1 from pg_temp._draw_p where lvl is null) then
    raise exception 'Bez vyplněné úrovně (doplňte skill_level nebo draw_category): %',
      (select string_agg(full_name, ', ') from pg_temp._draw_p where lvl is null);
  end if;

  select count(*), count(*) filter (where gender = 'female'), count(*) filter (where gender = 'male')
  into v_n, v_women, v_men
  from pg_temp._draw_p;

  if v_n < 2 or v_n % 2 = 1 then
    raise exception 'Do losu jde % hráčů (žen %, mužů %); potřeba je sudý počet. Upravte p_exclude_emails nebo p_include_maybe.',
      v_n, v_women, v_men;
  end if;
  v_half := v_n / 2;

  -- kategorie: ruční mají přednost, zbytek podle úrovně (shoda úrovně = náhoda)
  if (select count(*) from pg_temp._draw_p where draw_category = 'A') > v_half
     or (select count(*) from pg_temp._draw_p where draw_category = 'B') > v_half then
    raise exception 'Ručně zařazených do jedné kategorie je víc než polovina hráčů (%).', v_half;
  end if;

  -- chráněné ženy: nejnižší úroveň mezi losovanými ženami, jen když je žen víc
  if v_women > v_men then
    select min(lvl) into v_min_w_level from pg_temp._draw_p where gender = 'female';
    select coalesce(array_agg(id), '{}') into v_protected
    from pg_temp._draw_p where gender = 'female' and lvl = v_min_w_level;
    if cardinality(v_protected) > v_men then
      raise exception 'Žen s nejnižší úrovní je % a mužů jen %; všechny do smíšených párů dát nejde.',
        cardinality(v_protected), v_men;
    end if;
  else
    v_protected := '{}';
  end if;

  select count(*) into v_manual_a from pg_temp._draw_p where draw_category = 'A';

  -- náhodné pokusy, dokud nevyjde rozdělení splňující všechna pravidla
  for v_attempt in 1..5000 loop
    v_pairs := '{}';
    v_used  := '{}';

    -- kategorie: ruční mají přednost, zbytek podle úrovně; při shodě úrovně
    -- rozhoduje náhoda, v každém pokusu jinak
    select jsonb_object_agg(id::text, cat) into v_cat
    from (
      select id, draw_category as cat from pg_temp._draw_p where draw_category is not null
      union all
      select id,
             case when row_number() over (order by lvl desc, random()) <= v_half - v_manual_a
                  then 'A' else 'B' end
      from pg_temp._draw_p
      where draw_category is null
    ) c;

    -- pro hlášku při neúspěchu
    select count(*) filter (where gender <> case when v_women > v_men then 'female' else 'male' end::public.gender
                              and v_cat ->> id::text = 'A'),
           count(*) filter (where id = any (v_protected) and v_cat ->> id::text = 'B')
    into v_a_minor, v_prot_b
    from pg_temp._draw_p;

    -- méně početné pohlaví v náhodném pořadí; početnější s chráněnými napřed
    select array_agg(id order by random()) into v_minor_ids
    from pg_temp._draw_p
    where gender = case when v_women > v_men then 'male' else 'female' end::public.gender;
    select array_agg(id order by (id = any (v_protected)) desc, random()) into v_major_ids
    from pg_temp._draw_p
    where gender = case when v_women > v_men then 'female' else 'male' end::public.gender;

    v_ok := true;
    foreach m in array coalesce(v_minor_ids, '{}') loop
      v_found := null;
      foreach w in array v_major_ids loop
        if not (w = any (v_used)) and v_cat ->> w::text <> v_cat ->> m::text then
          v_found := w;
          exit;
        end if;
      end loop;
      if v_found is null then
        v_ok := false;
        exit;
      end if;
      v_used  := v_used || v_found;
      v_pairs := v_pairs || array[[m, v_found]];
    end loop;
    continue when not v_ok;

    -- všechny chráněné musí být ve smíšeném páru
    continue when not (v_protected <@ v_used);

    -- zbytek početnějšího pohlaví: páry A + B
    select coalesce(array_agg(x order by random()) filter (where v_cat ->> x::text = 'A'), '{}'),
           coalesce(array_agg(x order by random()) filter (where v_cat ->> x::text = 'B'), '{}')
    into v_rest_a, v_rest_b
    from unnest(v_major_ids) x
    where not (x = any (v_used));
    continue when cardinality(v_rest_a) <> cardinality(v_rest_b);

    for i in 1..cardinality(v_rest_a) loop
      v_pairs := v_pairs || array[[v_rest_a[i], v_rest_b[i]]];
    end loop;
    v_done := true;
    exit;
  end loop;

  if not v_done or cardinality(v_pairs) <> v_n then
    raise exception 'Los podle pravidel nejde: % žen s nejnižší úrovní z kategorie B musí hrát s mužem z kategorie A, mužů v A je ale jen %. Zařaďte ručně víc mužů do A (registrations.draw_category = ''A'') nebo upravte úrovně.',
      v_prot_b, v_a_minor;
  end if;

  -- uložení (přepíše předchozí los ročníku), páry v náhodném pořadí
  delete from public.draw_pairs dp where dp.edition_id = v_edition_id;
  insert into public.draw_pairs (edition_id, position, registration_1_id, registration_2_id)
  select v_edition_id, row_number() over (order by random()),
         -- v páru napřed hráč z kategorie A
         case when v_cat ->> v_pairs[k][1]::text = 'A' then v_pairs[k][1] else v_pairs[k][2] end,
         case when v_cat ->> v_pairs[k][1]::text = 'A' then v_pairs[k][2] else v_pairs[k][1] end
  from generate_subscripts(v_pairs, 1) k;

  raise notice 'Termín: %, hráčů: % (žen %, mužů %), chráněných žen: %',
    to_char(v_starts_at at time zone 'Europe/Prague', 'DD. MM. YYYY HH24:MI'),
    v_n, v_women, v_men, cardinality(v_protected);

  return query
  select dp.position,
         r1.full_name, (v_cat ->> r1.id::text),
         r2.full_name, (v_cat ->> r2.id::text),
         case when r1.gender <> r2.gender then 'smíšený'
              when r1.gender = 'female' then 'ženský' else 'mužský' end
  from public.draw_pairs dp
  join public.registrations r1 on r1.id = dp.registration_1_id
  join public.registrations r2 on r2.id = dp.registration_2_id
  where dp.edition_id = v_edition_id
  order by dp.position;
end;
$$;

revoke all on function public.draw_teams(int, text[], boolean, bigint) from public, anon, authenticated;
