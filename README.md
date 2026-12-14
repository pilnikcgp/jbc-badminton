# JBC badminton

Interní web badmintonového turnaje JBC ve smíšené čtyřhře: hero, představení,
registrace s veřejným seznamem, fotogalerie a historická tabulka umístění.

- **Frontend:** Vite + TypeScript bez frameworku, texty v `src/config.ts`
- **Backend:** Supabase (Postgres, Row Level Security)
- **Hosting:** Netlify (`netlify.toml`)

Web je neveřejný: `<meta name="robots" content="noindex">` a hlavička
`X-Robots-Tag: noindex` na Netlify.

## Obsah

1. [Založení Supabase projektu](#1-založení-supabase-projektu)
2. [Proměnné prostředí a lokální vývoj](#2-proměnné-prostředí-a-lokální-vývoj)
3. [Otevření a uzavření registrace](#3-otevření-a-uzavření-registrace)
4. [Úprava textů](#4-úprava-textů)
5. [Fotky: galerie a hero](#5-fotky-galerie-a-hero)
6. [Nasazení na Netlify](#6-nasazení-na-netlify)
7. [Historická data](#7-historická-data)
8. [Struktura databáze](#8-struktura-databáze)
9. [Vizuál (identita JIC)](#vizuál-identita-jic)

---

## 1. Založení Supabase projektu

1. [supabase.com](https://supabase.com) → **New project**. Region *Central EU (Frankfurt)*,
   heslo k databázi si uložte (web ho nepotřebuje). Data API nechte zapnuté.
2. **SQL Editor → New query** → vložte celý soubor
   `supabase/migrations/20260922120000_init.sql` → **Run**.
   Vytvoří tabulky, pohledy, RLS a funkci `register()`. Pak stejně spusťte
   další migrace ze složky `supabase/migrations/` v pořadí podle názvu
   (`20261014120000_format_poll.sql` přidává anketu o formátu turnaje,
   `20261014140000_skill_level.sql` neveřejnou otázku na úroveň,
   `20261016120000_unique_name.sql` zákaz duplicitních jmen v ročníku,
   `20261117120000_date_poll.sql` anketu o termínu a automatickou uzávěrku registrace,
   `20261201120000_date_poll_voters.sql` seznam, kdo už o termínu hlasoval,
   `20261215120000_live_draw.sql` živé losování týmů,
   `20261216120000_draw_timing.sql` časování animace losování,
   `20261217120000_draw_pot.sql` ruční zařazení hráček do koše,
   `20261218120000_draw_groups.sql` rozdělení týmů do dvou skupin).

   Web je s oběma migracemi kompatibilní v obou stavech: dokud databáze
   anketu (pohled `format_poll_results`) nebo úroveň (parametr `p_level`
   funkce `register`) nezná, příslušnou otázku skryje a registruje bez ní;
   po migraci ji zapne sám (stačí obnovit stránku). Úroveň se zjišťuje
   zkušebním voláním `register` s vyplněným honeypotem, které nic neuloží.
   **Úroveň je neveřejná:** nepatří do žádného pohledu, vidí ji jen
   organizátoři v Supabase (`select full_name, skill_level from registrations`).
   Pohled `format_poll_results` (stejně jako `registrations_public`) běží
   záměrně s právy vlastníka – nepřepínejte ho na `security_invoker`.
3. Nový dotaz → vložte celý `supabase/seed.sql` → **Run**. Nahraje ročníky
   2022–2026, hráče a páry. Na konci sám ověří počty účastí a úspěšnosti proti
   Excelu; při neshodě skončí chybou a nic neuloží. Výsledek „Success. No rows
   returned“ je v pořádku.
4. Kontrola (má vyjít 5 ročníků, 36 hráčů, 38 týmů):
   ```sql
   select (select count(*) from editions) rocniky,
          (select count(*) from players)  hraci,
          (select count(*) from teams)    tymy;
   ```

> **Uspávání:** bezplatný projekt se po zhruba týdnu bez provozu uspí a web
> pak nenačte data. Brání tomu GitHub Actions workflow
> `.github/workflows/supabase-keepalive.yml`, který v pondělí a ve čtvrtek pošle
> jeden čtecí dotaz. Když selže, GitHub pošle e-mail; projekt pak v Supabase
> probuďte (*Restore project*). Ručně ho spustíte v *Actions → Supabase
> keep-alive → Run workflow*. Při změně anon klíče ho aktualizujte i ve workflow.

## 2. Proměnné prostředí a lokální vývoj

Web potřebuje dvě proměnné. Najdete je v Supabase v **Project Settings → API**
(v novějším rozhraní *API Keys* a *Data API*, případně tlačítko *Connect*):

| Proměnná | Hodnota |
|---|---|
| `VITE_SUPABASE_URL` | `https://<ref>.supabase.co` (bez `/rest/v1` a bez lomítka na konci) |
| `VITE_SUPABASE_ANON_KEY` | klíč **anon / public** (začíná `eyJ…`, záložka *Legacy API keys*) |

Anon klíč je veřejný: skončí v JavaScriptu stránky a data chrání RLS.
**Nikdy nepoužívejte `service_role` (secret) klíč**, ten RLS obchází.

Lokálně:

```bash
cp .env.example .env.local      # doplňte obě hodnoty
npm install
npm run dev                     # http://localhost:5173
npm run build                   # kontrola typů + produkční build do dist/
```

## 3. Otevření a uzavření registrace

Registrace se vždy týká **aktuálního ročníku = ročníku s nejvyšším `year`**
v tabulce `editions`. Web podle jeho stavu (`status`) zobrazí formulář, nebo
hlášku, že registrace je uzavřená.

**Před otevřením registrace je potřeba založit nový ročník v `editions`
se stavem `registration_open`.** V Supabase → SQL Editor:

```sql
insert into editions (year, title, status)
values (2027, 'JBC 2027', 'registration_open');
```

(Nebo v *Table Editor → editions → Insert row*.)

| Akce | SQL |
|---|---|
| Doplnit termín a místo | `update editions set date = '2027-03-14', venue = 'Hala X, Brno' where year = 2027;` |
| Uzavřít registraci | `update editions set status = 'registration_closed' where year = 2027;` |
| Znovu otevřít | `update editions set status = 'registration_open' where year = 2027;` |
| Ročník bez registrace | stav `planned`: web ukáže „Registrace zatím není otevřená“ |
| Po turnaji | `update editions set status = 'finished' where year = 2027;` |

Stavy: `planned` → `registration_open` → `registration_closed` → `in_progress` → `finished`.
Změna se na webu projeví hned po obnovení stránky, deploy není potřeba.

**Přihlášky** (včetně e-mailů a poznámek) vidíte jen v Supabase, web je nikdy
nevrací:

```sql
select full_name, email, gender, note, created_at
from registrations
where edition_id = (select id from editions where year = 2027)
order by created_at;
```

Opravy a mazání přihlášek dělejte také v Supabase (Table Editor nebo SQL).
Jeden e-mail i jedno jméno může být v ročníku přihlášené jen jednou (velikost písmen
a nadbytečné mezery se ignorují, diakritika ne). Kontrola jmen je v migraci
`20261016120000_unique_name.sql`.

**Automatická uzávěrka:** když má ročník vyplněné `registration_closes_at`,
web od toho okamžiku nové přihlášky nepřijme (organizátoři v Supabase ano).

### Anketa o termínu

Termíny jsou v tabulce `date_options` (jeden řádek = začátek termínu),
okno hlasování v `editions.date_poll_opens_at` a `date_poll_closes_at`.
Pro ročník 2027 vše nastavuje `supabase/date_poll_2027.sql` (spustit
v SQL Editoru po migraci). Sekce „Výběr termínu“ se na webu ukáže od začátku
hlasování, po uzávěrce zůstanou jen výsledky. Hlasovat můžou jen přihlášení
(e-mailem z registrace); opakované hlasování přepíše předchozí. Veřejně jsou
jen součty a seznam přihlášených s vyznačením, kdo už hlasoval (ne jak).
Detail vidí organizátoři:

```sql
select r.full_name,
       to_char(o.starts_at at time zone 'Europe/Prague', 'DD. MM. HH24:MI') as termin,
       v.answer
from date_votes v
join registrations r on r.id = v.registration_id
join date_options o on o.id = v.option_id
order by o.starts_at, v.answer, r.full_name;
```

### Losování týmů

Pravidla, funkce a práva popisuje hlavička migrace `20261215120000_live_draw.sql`.
Kontrola na skutečných datech (nic neukládá, jen v SQL Editoru):

```sql
select jsonb_pretty(private.draw_overview());
```

**Skupiny.** Po posledním tahu automat v téže show rozdělí týmy do Skupiny 1
a 2: ženské týmy rovnoměrně, pak co nejmenší rozdíl průměrné síly týmů
(součet úrovní obou hráčů); mezi stejně dobrými rozděleními rozhodne náhoda.
Skupina se ukládá do `draw_picks.group_no`.

**Ruční zařazení do koše.** Koš A tvoří muži a K nejzkušenějších
nechráněných hráček (při shodě úrovně rozhodne los). Konkrétní hráčku lze
dát napevno do koše A nebo B (`NULL` = zpět na automatiku); muži jsou vždy v A
a chráněná hráčka do A nesmí:

```sql
update registrations set draw_pot = 'A'
where full_name in ('Jméno Příjmení') and edition_id = (select id from editions where year = 2027);
```

#### Den losování

**Předem (jednou):**

1. Vítězný termín: `update editions set winning_date_option_id = <id> where year = 2027;`
   (id najdete dotazem v `date_options`).
2. Náhradník (organizátor): `update registrations set is_substitute = true where email = '...';`
3. Datum a čas živého losování v textu: `src/config.ts` → `draw.scheduled`
   (commit do `main`, Netlify nasadí samo).
4. V Supabase *Realtime → Settings* nechte povolený veřejný přístup (*Allow
   public access*); kdyby nebyl, web start zachytí do 10 s pravidelnou kontrolou.

**Zkušební losování:** `/admin` → *Zkušební losování*. Přehraje celou show jen
vám (včetně zvuku), nic neukládá; dá se pouštět opakovaně.

**Ostré losování:** `/admin` → *Spustit losování* → *Ano, spustit*. Všem s
otevřeným webem se do pár sekund spustí odpočet a show (cca 2 minuty); kdo
přijde později, uvidí rovnou průběh nebo výsledek. Spouští se jen kliknutím.

**V nouzi: smazat a losovat znovu.** Smaže ostré losování ročníku (koše, tahy,
skupiny); web se vrátí do stavu „Losování začne…“ a v adminu jde losovat znovu:

```sql
delete from draws where edition_id = (select id from editions where year = 2027);
```

#### Admin účet a přihlášení kódem (jednou)

Losuje se na stránce **`/admin`** (bez odkazu z menu, `noindex`). Přihlášení je
šestimístným kódem z e-mailu, ne odkazem (filtry Microsoft 365 odkazy
předem „proklikávají“).

1. **Authentication → Sign In / Providers:** vypněte *Allow new users to sign up*.
   U poskytovatele *Email* nechte zapnuté přihlášení e-mailem a délku kódu
   (*Email OTP Length*) nastavte na 6.
2. **Authentication → Emails → Templates → Magic Link:** v textu nahraďte
   `{{ .ConfirmationURL }}` za `{{ .Token }}`, např. „Váš kód: {{ .Token }}“.
3. **Authentication → Users → Add user → Create new user:** váš e-mail,
   zaškrtnout *Auto Confirm User* (heslo libovolné, nepoužívá se).
4. V SQL Editoru přidejte účet mezi organizátory:

   ```sql
   insert into admins (user_id) select id from auth.users where email = 'vas@email.cz';
   ```

Vestavěné odesílání e-mailů v Supabase má nízký hodinový limit; kód si
nevyžadujte mnohokrát po sobě.

**Záloha: přihlášení heslem.** Kód z e-mailu potřebuje funkční SMTP
(*Authentication → Emails → SMTP Settings*; firemní Microsoft 365 s heslem
k osobní schránce nefunguje). Do té doby se na `/admin` přihlaste tlačítkem
*Přihlásit heslem*. Heslo k účtu nastavíte v SQL Editoru (použijte jiné heslo
než k poště):

```sql
update auth.users
set encrypted_password = extensions.crypt('dlouhe-jedinecne-heslo', extensions.gen_salt('bf'))
where email = 'vas@email.cz';
```

## 4. Úprava textů

Všechny texty jsou v **`src/config.ts`**: název akce, horní menu (`nav`),
perex a kroky časové osy (`timeline`), možnosti ankety, časté otázky (`faq.items`,
novou otázku stačí připsat na konec), hlášky formuláře a nadpisy sekcí.

**Časová osa:** aktuální krok se mění sám podle data v `until` u každého kroku
(poslední den kroku). Podle aktuálního kroku se mění i tlačítko v menu
(`nav.ctaByStep`: Registrace → Hlasovat). Ručně jde krok vynutit v
`timeline.current` (`registration`, `date`, `format`, `tournament` místo `'auto'`).
Upravte, commitněte a pushněte do `main`, Netlify web nasadí samo.

**Detaily kroků** (datum, místo, formát…) doplníte u kroku do `detail`,
např. `detail: 'do 8. 1. 2027'`. Prázdný `detail: ''` se nezobrazí.

Rok v nadpisu hero se bere z tabulky `editions` (viz bod 3).

## 5. Fotky: galerie a hero

### Galerie

1. Originální fotky (JPG, PNG, HEIC, …) vložte do složky `gallery-originals/`.
   Složka není v gitu, originály mohou být velké.
2. Spusťte:
   ```bash
   npm run gallery
   ```
   Skript vytvoří WebP náhledy (`public/gallery/thumb/`, šířka 640 px) a plné
   velikosti (`public/gallery/full/`, delší strana max. 2000 px), otočí fotky
   podle EXIF, zahodí metadata včetně GPS a zapíše `public/gallery/manifest.json`.
   Už zpracované fotky přeskočí.
3. Commitněte obsah `public/gallery/` a pushněte.

- Pořadí v galerii je abecední podle názvu souboru (`01-…`, `02-…`).
- Popisky (volitelné): `gallery-originals/popisky.json`, např.
  `{ "01-finale.jpg": "Finále 2026" }`.
- Web zobrazuje přesně fotky, které jsou v `gallery-originals/`: co tam chybí,
  skript z `public/gallery/` odstraní.
- První fotka je v mřížce velká (2 × 2 dlaždice, na mobilu přes celou šířku),
  ostatní se řadí vedle ní po čtyřech. Úplný obdélník bez mezer vyjde při
  5, 9, 13… fotkách (1 velká + násobek čtyř).

### Hero fotka

Nahraďte `public/hero.jpg` (na šířku, ideálně cca 2400 px a do 400 kB, např.
přes [squoosh.app](https://squoosh.app)). Podle manuálu JIC: autentický moment,
vždy s lidmi, pozitivní emoce, lidé blízko u sebe, žádné prázdné sportoviště.
Plocha s názvem leží vedle fotky (desktop) nebo pod ní (mobil, tablet), takže
fotka může být i skupinová přes celou šířku. Pixelové čtverce překrývají jen
rohy fotky: na desktopu oba horní rohy, na mobilu oba dolní. V těch místech má
být zeď nebo podlaha, ne obličeje. Při výměně fotky projděte hero na mobilu
i na desktopu; případně upravte pozice čtverců (`.px-photo-*`, `.px-step-*`)
a výřez (`object-position` u `.hero-image`) v `src/styles.css`. Popis pro
čtečky obrazovky: `hero.imageAlt` v `src/config.ts`.

## Vizuál (identita JIC)

Vzhled vychází z *Design manuálu JIC 2.0*. Pravidla jsou v `src/styles.css`
(tokeny na začátku souboru):

- Fialová `#640ABA` pro texty, tlačítka a logo; lila, modrá, zelená, žlutá,
  korálová a růžová jen jako pozadí. Bílý text jen na fialové.
- Sekce střídají bílou a lila; oddělovače a hero tvoří čtverce pixelové mřížky
  (5 čtverců na kratší stranu hero). Ostré rohy, žádné stíny, jen světlý režim.
- **Písma:** zatím volné náhrady z Google Fonts – Archivo za GT America,
  Fraunces za GT Super Display. Po potvrzení webové licence brandových písem
  přidejte jejich `@font-face` (soubory `.woff2` do `public/fonts/`) a upravte
  proměnné `--font-sans` a `--font-display` v `src/styles.css`; odkaz na Google
  Fonts v `index.html` pak smažte.
- **Logo JIC v patičce:** soubor z brand kitu (složka `02_Logo`, ideálně SVG)
  uložte do `public/brand/` a v `src/config.ts` nastavte `footer.logo`, např.
  `'/brand/jic-logo.svg'`. Dokud tam logo není, zobrazí se textový odkaz „JIC“.
  Logo se nesmí deformovat ani přebarvovat.

## 6. Nasazení na Netlify

1. Netlify → **Add new site → Import an existing project → GitHub** →
   `pilnikcgp/jbc-badminton`. Build se načte z `netlify.toml`
   (`npm run build`, složka `dist`, Node 22), nic neměňte.
2. **Site configuration → Environment variables → Add a variable** (ručně):
   `VITE_SUPABASE_URL` a `VITE_SUPABASE_ANON_KEY` (bod 2).
   - *Contains secret values* **nezaškrtávejte**: klíč patří do výsledného
     JavaScriptu a Netlify by build zastavilo.
   - Scope: všechny (nebo aspoň *Builds*), stejné hodnoty pro všechny kontexty.
3. **Deploys → Trigger deploy**. Po každé změně proměnných je potřeba nový deploy.
4. Každý push do `main` se nasadí automaticky.

Když web píše „Výsledky se nepodařilo načíst“: zkontrolujte hodnoty proměnných
(překlep, mezera navíc), jestli po jejich změně proběhl nový deploy a jestli
Supabase projekt není uspaný.

## 7. Historická data

Zdroj: `data/JBC_umisteni_vsechny_rocniky.xlsx` (list `List1`: ročníky v řádku 5
od sloupce M, počty týmů v řádku 6, jména ve sloupci H od řádku 7).

```bash
npm run import:history          # Excel → supabase/seed.sql
```

- Páry se skládají z hráčů se stejným umístěním ve stejném roce. Skript ověří,
  že každé umístění 1…N má přesně dva hráče a počty týmů sedí s řádkem 6
  (a s kontrolními součty 2022: 6, 2023: 6, 2024: 10, 2025: 8, 2026: 8).
  Při porušení skončí chybou s popisem, co nesedí.
- Sloupec pro nový ročník v Excelu (R, S, …) skript načte automaticky.
- `supabase/seed.sql` je generovaný, needitujte ho ručně. Po přegenerování ho
  spusťte v SQL Editoru. Seed je opakovatelný: ročníky a hráče jen doplní
  (ruční úpravy názvu, termínu a stavu zůstanou), páry importovaných ročníků
  přepíše, přihlášek se nedotkne.

Sloupec nového ročníku se v tabulce na webu objeví sám, jakmile má v databázi
aspoň jeden tým s vyplněným umístěním.

## 8. Struktura databáze

| Objekt | Účel |
|---|---|
| `editions` | ročníky: rok, název, termín, místo, stav, `poll_url` (fáze 2) |
| `players` | hráči (jméno je unikátní) |
| `teams` | páry v ročníku a konečné umístění (fáze 3 na ně naváže zápasy) |
| `registrations` | přihlášky včetně `preferred_format` (anketa) a neveřejné `skill_level` (úroveň pro los); `player_id` pro propojení s hráčem ve fázi 3 |
| `current_edition` | pohled: aktuální ročník (nejvyšší `year`) |
| `edition_summary` | pohled: počet týmů a zda má ročník výsledky |
| `player_results` | pohled: hráč × ročník, umístění, spoluhráč, úspěšnost |
| `player_stats` | pohled: počet účastí a průměrná úspěšnost |
| `registrations_public` | pohled: jen jméno a pohlaví přihlášených v aktuálním ročníku |
| `format_poll_results` | pohled: počet hlasů pro každý formát turnaje v aktuálním ročníku (bez voleb jednotlivců) |
| `register()` | funkce pro registraci z webu (honeypot, validace, hlášky) |

Úspěšnost v ročníku = `1 − (umístění − 1) / (počet týmů − 1)`; průměr se
počítá přes ročníky, kterých se hráč účastnil.

**Oprávnění anonymního návštěvníka:** čtení `editions`, `players`, `teams`
a pohledů; vkládání do `registrations` jen pro ročník ve stavu
`registration_open`. Čtení, úpravy ani mazání přihlášek nejsou z webu možné.
