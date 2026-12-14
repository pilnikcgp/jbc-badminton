import { supabase } from './supabase';

export type EditionStatus =
  | 'planned'
  | 'registration_open'
  | 'registration_closed'
  | 'in_progress'
  | 'finished';

export type Gender = 'male' | 'female';

export type TournamentFormat = 'mixed_doubles' | 'gender_doubles' | 'mixed_singles' | 'gender_singles';

export type SkillLevel = 'none' | 'beginner' | 'intermediate' | 'advanced';

export interface PollResult {
  format: TournamentFormat;
  position: number;
  votes: number;
}

export interface Edition {
  id: number;
  year: number;
  title: string;
  date: string | null;
  venue: string | null;
  status: EditionStatus;
  poll_url: string | null;
  /** Sloupce z migrace 20261117120000; před ní chybí (undefined). */
  registration_closes_at?: string | null;
  date_poll_opens_at?: string | null;
  date_poll_closes_at?: string | null;
}

export interface DatePollOption {
  option_id: number;
  starts_at: string;
  yes: number;
  maybe: number;
  no: number;
  voters: number;
  opens_at: string | null;
  closes_at: string | null;
}

export type DateAnswer = 'yes' | 'maybe' | 'no';
export type VoteResult = 'ok' | 'not_registered' | 'poll_closed' | 'invalid';

export interface EditionSummary {
  edition_id: number;
  year: number;
  title: string;
  team_count: number;
  has_results: boolean;
}

export interface PlayerResult {
  player_id: number;
  full_name: string;
  edition_id: number;
  year: number;
  placement: number | null;
  team_count: number;
  partner_name: string;
  success: number | null;
}

export interface PlayerStats {
  player_id: number;
  full_name: string;
  participations: number;
  avg_success: number | null;
}

export interface PublicRegistration {
  full_name: string;
  gender: Gender;
  created_at: string;
}

/** 'duplicate_name' vrací databáze až po migraci 20261016120000_unique_name. */
export type RegisterResult = 'ok' | 'duplicate_email' | 'duplicate_name' | 'registration_closed' | 'invalid';

function unwrap<T>({ data, error }: { data: T | null; error: { message: string } | null }): T {
  if (error) throw new Error(error.message);
  return data as T;
}

export async function fetchCurrentEdition(): Promise<Edition | null> {
  const res = await supabase.from('current_edition').select('*').maybeSingle();
  return unwrap(res) as Edition | null;
}

export async function fetchHistory() {
  const [editions, results, stats] = await Promise.all([
    supabase.from('edition_summary').select('*').order('year'),
    supabase
      .from('player_results')
      .select('player_id, full_name, edition_id, year, placement, team_count, partner_name, success'),
    supabase.from('player_stats').select('*'),
  ]);
  return {
    editions: unwrap(editions) as EditionSummary[],
    results: unwrap(results) as PlayerResult[],
    stats: unwrap(stats) as PlayerStats[],
  };
}

export async function fetchRegistrations(): Promise<PublicRegistration[]> {
  const res = await supabase.from('registrations_public').select('*');
  return unwrap(res) as PublicRegistration[];
}

/**
 * Souhrn ankety pro aktuální ročník: počty hlasů, žádné volby jednotlivců.
 * Vrací null, když databáze anketu ještě nemá (migrace 20261014120000 zatím
 * neproběhla) – frontend pak otázku i graf skryje a registruje postaru.
 */
export async function fetchPollResults(): Promise<PollResult[] | null> {
  const res = await supabase.from('format_poll_results').select('*').order('position');
  // PGRST205 = PostgREST pohled nezná, 42P01 = relace neexistuje
  if (res.error && ['PGRST205', '42P01'].includes(res.error.code)) return null;
  return unwrap(res) as PollResult[];
}

/**
 * Zná databáze otázku na úroveň (migrace 20261014140000)? Úroveň je neveřejná,
 * takže ji nelze poznat z pohledu; zavoláme proto register() s vyplněným
 * honeypotem a parametrem p_level. Nová funkce na honeypot vrátí 'ok' a nic
 * neuloží, stará funkce parametr nezná → PostgREST vrátí PGRST202.
 */
export async function supportsSkillLevel(): Promise<boolean> {
  const res = await supabase.rpc('register', {
    p_full_name: '',
    p_email: '',
    p_gender: '',
    p_format: null,
    p_level: null,
    p_note: null,
    p_website: 'capability-probe',
  });
  if (res.error?.code === 'PGRST202') return false;
  unwrap(res);
  return true;
}

/**
 * Termíny ankety o termínu se součty odpovědí. Vrací null, když databáze
 * anketu ještě nemá (migrace 20261117120000 zatím neproběhla).
 */
export async function fetchDatePoll(): Promise<DatePollOption[] | null> {
  const res = await supabase.from('date_poll_results').select('*').order('starts_at');
  if (res.error && ['PGRST205', '42P01'].includes(res.error.code)) return null;
  return unwrap(res) as DatePollOption[];
}

export interface DatePollVoter {
  full_name: string;
  has_voted: boolean;
}

/**
 * Přihlášení aktuálního ročníku s příznakem, zda už hlasovali o termínu.
 * Vrací null, když databáze pohled ještě nemá (migrace 20261201120000).
 */
export async function fetchDatePollVoters(): Promise<DatePollVoter[] | null> {
  const res = await supabase.from('date_poll_voters').select('*');
  if (res.error && ['PGRST205', '42P01'].includes(res.error.code)) return null;
  return unwrap(res) as DatePollVoter[];
}

export async function voteDates(input: {
  email: string;
  votes: Record<number, DateAnswer>;
  website: string;
}): Promise<VoteResult> {
  const res = await supabase.rpc('vote_dates', {
    p_email: input.email,
    p_votes: input.votes,
    p_website: input.website,
  });
  return unwrap(res) as VoteResult;
}

/** Řádek veřejného pohledu losování (jen jména, tahy postupně podle času). */
export interface DrawPublic {
  started_at: string;
  countdown_ms: number;
  spin_a_ms: number;
  gap_ms: number;
  spin_b_ms: number;
  fly_ms: number;
  hold_ms: number;
  pick_ms: number;
  group_intro_ms: number;
  group_step_ms: number;
  team_count: number;
  pot_a: string[];
  pot_b: string[];
  substitutes: string[];
  picks: { round: number; a: string; b: string | null; group: number | null }[];
}

/** null = ostré losování ještě nezačalo (nebo databáze losování nezná). */
export async function fetchDrawPublic(): Promise<DrawPublic | null> {
  const res = await supabase.from('draw_public').select('*').maybeSingle();
  if (res.error && ['PGRST205', '42P01'].includes(res.error.code)) return null;
  return unwrap(res) as DrawPublic | null;
}

/** Čas serveru (ms) a odhad rozdílu proti hodinám prohlížeče. */
export async function fetchServerOffset(): Promise<number> {
  const t0 = Date.now();
  const res = await supabase.rpc('server_now');
  const t1 = Date.now();
  const server = Date.parse(unwrap(res) as string);
  return server - (t0 + t1) / 2;
}

export async function register(input: {
  fullName: string;
  email: string;
  gender: Gender;
  /** null = databáze ještě nemá anketu, parametr se neposílá. */
  format: TournamentFormat | null;
  /** null = databáze ještě nezná úroveň, parametr se neposílá. */
  level: SkillLevel | null;
  website: string;
}): Promise<RegisterResult> {
  const res = await supabase.rpc('register', {
    p_full_name: input.fullName,
    p_email: input.email,
    p_gender: input.gender,
    ...(input.format ? { p_format: input.format } : {}),
    ...(input.level ? { p_level: input.level } : {}),
    // p_note se neposílá: pole Poznámka ve formuláři není, funkce má default null
    p_website: input.website,
  });
  return unwrap(res) as RegisterResult;
}
