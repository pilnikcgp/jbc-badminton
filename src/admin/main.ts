// Organizátorská stránka /admin: přihlášení kódem z e-mailu, přehled losování,
// zkušební a ostré losování. Veřejný web tento kód nenačítá.
import '../styles.css';
import './admin.css';
import { createClient, type Session } from '@supabase/supabase-js';
import { site } from '../config';
import { escapeHtml } from '../lib/format';
import { createDrawStage, type DrawTiming } from '../draw/stage';
import { createDrawSound } from '../draw/sound';

const drawSound = createDrawSound();

const url = import.meta.env.VITE_SUPABASE_URL as string;
const anonKey = import.meta.env.VITE_SUPABASE_ANON_KEY as string;
const supabase = createClient(url, anonKey, {
  auth: { persistSession: true, autoRefreshToken: true, detectSessionInUrl: false },
});

const root = document.getElementById('admin')!;
const logoutBtn = document.querySelector<HTMLButtonElement>('.admin-logout')!;

const LEVELS: Record<string, string> = Object.fromEntries(
  site.registration.levels.map((l) => [l.value, l.label]),
);
const timeFmt = new Intl.DateTimeFormat('cs-CZ', { timeZone: 'Europe/Prague', hour: '2-digit', minute: '2-digit' });
const dateFmt = new Intl.DateTimeFormat('cs-CZ', {
  timeZone: 'Europe/Prague',
  weekday: 'long',
  day: 'numeric',
  month: 'long',
  year: 'numeric',
  hour: 'numeric',
  minute: '2-digit',
});

interface Overview {
  code: string;
  message?: string;
  year: number;
  winning_date: string | null;
  registration_closed: boolean;
  drawn_at: string | null;
  check: { code: string; message: string };
  min_beginner_pairs: number | null;
  counts: { total: number; men: number; women: number; protected: number; mixed_teams: number; female_teams: number };
  participants: { name: string; gender: 'male' | 'female'; level: string; protected: boolean; manual?: boolean; pot: string }[];
  excluded: { name: string; reason: string }[];
}

interface RpcResult {
  code: string;
  message: string;
  [k: string]: unknown;
}

// ---------------------------------------------------------------------------
// Přihlášení kódem z e-mailu
// ---------------------------------------------------------------------------

function authErrorText(err: { message?: string; status?: number; code?: string }) {
  const m = (err.message ?? '').toLowerCase();
  if (m.includes('signups not allowed') || m.includes('user not found') || err.code === 'otp_disabled')
    return 'Pro tento e-mail není organizátorský účet.';
  if (err.status === 429 || m.includes('rate limit') || m.includes('security purposes'))
    return 'Kód už odešel nedávno. Počkejte chvíli a zkuste to znovu.';
  if (m.includes('expired') || m.includes('invalid')) return 'Kód je neplatný nebo vypršel. Vyžádejte si nový.';
  return 'Přihlášení se nepodařilo. Zkuste to prosím znovu.';
}

/** Česká hláška + technický text ze Supabase (pro dohledání v Auth Logs). */
function withDetail(text: string, err: { message?: string; code?: string; status?: number } | null) {
  const detail = [err?.status, err?.code, err?.message].filter(Boolean).join(' · ');
  return detail ? `${text} (${detail})` : text;
}

function renderLogin(prefill = '') {
  logoutBtn.hidden = true;
  root.innerHTML = `
    <section class="admin-card admin-login">
      <h1>Přihlášení organizátora</h1>
      <p>Pošleme vám šestimístný kód na e-mail.</p>
      <form class="admin-form" data-step="email" novalidate>
        <div class="field">
          <label for="adm-email">E-mail</label>
          <input id="adm-email" name="email" type="email" required autocomplete="email" value="${escapeHtml(prefill)}" />
        </div>
        <p class="form-message" role="status" hidden></p>
        <div class="admin-actions">
          <button type="submit" class="btn">Poslat kód</button>
          <button type="button" class="btn btn-ghost" data-password>Přihlásit heslem</button>
        </div>
      </form>
    </section>`;
  const form = root.querySelector<HTMLFormElement>('form')!;
  form.querySelector('[data-password]')!.addEventListener('click', () =>
    renderPassword(String(new FormData(form).get('email') ?? '').trim()),
  );
  const msg = form.querySelector<HTMLElement>('.form-message')!;
  const btn = form.querySelector<HTMLButtonElement>('button[type="submit"]')!;
  form.addEventListener('submit', async (e) => {
    e.preventDefault();
    const email = String(new FormData(form).get('email') ?? '').trim();
    if (!form.checkValidity()) {
      showMsg(msg, 'Zadejte platný e-mail.', 'error');
      return;
    }
    btn.disabled = true;
    const { error } = await supabase.auth.signInWithOtp({ email, options: { shouldCreateUser: false } });
    btn.disabled = false;
    if (error) {
      showMsg(msg, withDetail(authErrorText(error), error), 'error');
      return;
    }
    renderCode(email);
  });
}

// Záloha, dokud nefunguje odesílání e-mailů (SMTP): heslo k účtu v Supabase.
function renderPassword(prefill = '') {
  logoutBtn.hidden = true;
  root.innerHTML = `
    <section class="admin-card admin-login">
      <h1>Přihlášení heslem</h1>
      <p>Heslo k organizátorskému účtu v Supabase (ne k firemní poště).</p>
      <form class="admin-form" novalidate>
        <div class="field">
          <label for="adm-email">E-mail</label>
          <input id="adm-email" name="email" type="email" required autocomplete="username" value="${escapeHtml(prefill)}" />
        </div>
        <div class="field">
          <label for="adm-password">Heslo</label>
          <input id="adm-password" name="password" type="password" required autocomplete="current-password" />
        </div>
        <p class="form-message" role="status" hidden></p>
        <div class="admin-actions">
          <button type="submit" class="btn">Přihlásit</button>
          <button type="button" class="btn btn-ghost" data-otp>Přihlásit kódem z e-mailu</button>
        </div>
      </form>
    </section>`;
  const form = root.querySelector<HTMLFormElement>('form')!;
  const msg = form.querySelector<HTMLElement>('.form-message')!;
  const btn = form.querySelector<HTMLButtonElement>('button[type="submit"]')!;
  form.querySelector('[data-otp]')!.addEventListener('click', () =>
    renderLogin(String(new FormData(form).get('email') ?? '').trim()),
  );
  (prefill ? form.querySelector<HTMLInputElement>('#adm-password') : form.querySelector<HTMLInputElement>('#adm-email'))!.focus();
  form.addEventListener('submit', async (e) => {
    e.preventDefault();
    const data = new FormData(form);
    const email = String(data.get('email') ?? '').trim();
    const password = String(data.get('password') ?? '');
    if (!form.checkValidity()) {
      showMsg(msg, 'Vyplňte e-mail i heslo.', 'error');
      return;
    }
    btn.disabled = true;
    const res = await supabase.auth.signInWithPassword({ email, password });
    btn.disabled = false;
    if (res.error || !res.data.session) {
      const text =
        res.error?.code === 'invalid_credentials' || /invalid login/i.test(res.error?.message ?? '')
          ? 'Nesprávný e-mail nebo heslo.'
          : authErrorText(res.error ?? {});
      showMsg(msg, withDetail(text, res.error), 'error');
      return;
    }
    renderDashboard(res.data.session);
  });
}

function renderCode(email: string) {
  root.innerHTML = `
    <section class="admin-card admin-login">
      <h1>Zadejte kód</h1>
      <p>Kód jsme poslali na <strong>${escapeHtml(email)}</strong>. Platí krátce, nejvýš hodinu.</p>
      <form class="admin-form" novalidate>
        <div class="field">
          <label for="adm-code">Kód z e-mailu</label>
          <input id="adm-code" name="code" inputmode="numeric" autocomplete="one-time-code"
                 pattern="[0-9]{6}" maxlength="6" required class="admin-code" />
        </div>
        <p class="form-message" role="status" hidden></p>
        <div class="admin-actions">
          <button type="submit" class="btn">Přihlásit</button>
          <button type="button" class="btn btn-ghost" data-back>Jiný e-mail</button>
        </div>
      </form>
    </section>`;
  const form = root.querySelector<HTMLFormElement>('form')!;
  const msg = form.querySelector<HTMLElement>('.form-message')!;
  const btn = form.querySelector<HTMLButtonElement>('button[type="submit"]')!;
  const input = form.querySelector<HTMLInputElement>('#adm-code')!;
  input.focus();
  form.querySelector('[data-back]')!.addEventListener('click', () => renderLogin(email));
  form.addEventListener('submit', async (e) => {
    e.preventDefault();
    const token = input.value.replace(/\s/g, '');
    if (!/^\d{6}$/.test(token)) {
      showMsg(msg, 'Kód má šest číslic.', 'error');
      return;
    }
    btn.disabled = true;
    const { data, error } = await supabase.auth.verifyOtp({ email, token, type: 'email' });
    btn.disabled = false;
    if (error || !data.session) {
      showMsg(msg, withDetail(authErrorText(error ?? {}), error), 'error');
      return;
    }
    renderDashboard(data.session);
  });
}

function showMsg(el: HTMLElement, text: string, kind: 'ok' | 'error' | 'info') {
  el.textContent = text;
  el.className = `form-message notice notice-${kind}`;
  el.hidden = false;
}

// ---------------------------------------------------------------------------
// Přehled a losování
// ---------------------------------------------------------------------------

async function rpc<T>(fn: string): Promise<T> {
  const { data, error } = await supabase.rpc(fn);
  if (error) throw error;
  return data as T;
}

async function renderDashboard(session: Session) {
  logoutBtn.hidden = false;
  root.innerHTML = `<p class="muted">Načítám přehled…</p>`;
  let ov: Overview;
  try {
    ov = await rpc<Overview>('draw_overview');
  } catch (err) {
    console.error(err);
    root.innerHTML = `<p class="notice notice-error">Přehled se nepodařilo načíst. Obnovte stránku.</p>`;
    return;
  }
  if (ov.code === 'not_admin') {
    root.innerHTML = `
      <section class="admin-card">
        <p class="notice notice-error">Účet ${escapeHtml(session.user.email ?? '')} nemá oprávnění losovat.</p>
      </section>`;
    return;
  }

  const c = ov.counts;
  const canDraw = ov.check.code === 'ok' && !ov.drawn_at;
  const byPot = (pot: string) => ov.participants.filter((p) => p.pot === pot);
  const tie = byPot('A/B (los)');
  const certainAWomen = byPot('A').filter((p) => p.gender === 'female').length;
  const tieSlots = c.female_teams - certainAWomen;
  const person = (p: Overview['participants'][number]) =>
    `<li>${escapeHtml(p.name)}${p.protected ? ' <span class="admin-tag">chráněná</span>' : ''}${
      p.manual ? ' <span class="admin-tag">ručně</span>' : ''
    }</li>`;

  root.innerHTML = `
    <h1 class="admin-title">Losování ${ov.year}</h1>

    <section class="admin-card">
      <h2>Stav</h2>
      <dl class="admin-facts">
        <div><dt>Vítězný termín</dt><dd>${ov.winning_date ? escapeHtml(dateFmt.format(new Date(ov.winning_date))) : 'není nastavený'}</dd></div>
        <div><dt>Registrace</dt><dd>${ov.registration_closed ? 'uzavřená' : 'otevřená'}</dd></div>
        <div><dt>Ostré losování</dt><dd>${ov.drawn_at ? `proběhlo v ${timeFmt.format(new Date(ov.drawn_at))}` : 'zatím neproběhlo'}</dd></div>
      </dl>
      ${
        ov.drawn_at
          ? ''
          : `<p class="notice ${ov.check.code === 'ok' ? 'notice-ok' : 'notice-error'} admin-check">
               ${ov.check.code === 'ok' ? 'Kontroly v pořádku: ' : 'Losovat teď nejde: '}${escapeHtml(ov.check.message)}
             </p>`
      }
    </section>

    <section class="admin-card">
      <h2>Účastníci losování</h2>
      <ul class="admin-numbers">
        <li><strong>${c.total}</strong> celkem</li>
        <li><strong>${c.men}</strong> hráčů</li>
        <li><strong>${c.women}</strong> hráček</li>
        <li><strong>${c.protected}</strong> z toho chráněných</li>
        <li><strong>${c.mixed_teams}</strong> smíšených týmů</li>
        <li><strong>${c.female_teams}</strong> ženských týmů</li>
        <li>týmy dvou začátečníků (minimum): <strong>${ov.min_beginner_pairs ?? '–'}</strong></li>
      </ul>
      <div class="admin-pots">
        <div class="admin-pot admin-pot-a">
          <h3>Koš A</h3>
          <ul>${byPot('A').map(person).join('')}</ul>
          ${
            tie.length
              ? `<p class="admin-tie">Losem ${tieSlots} z ${tie.length} (stejná úroveň):</p><ul>${tie.map(person).join('')}</ul>`
              : ''
          }
        </div>
        <div class="admin-pot admin-pot-b">
          <h3>Koš B</h3>
          <ul>${byPot('B').map(person).join('')}</ul>
          ${tie.length ? `<p class="admin-tie">+ zbylé hráčky ze shody úrovně</p>` : ''}
        </div>
      </div>
      <details class="admin-details">
        <summary>Úrovně účastníků</summary>
        <table class="admin-table">
          <thead><tr><th>Jméno</th><th>Hraje jako</th><th>Úroveň</th><th>Koš</th></tr></thead>
          <tbody>${ov.participants
            .map(
              (p) => `<tr><td>${escapeHtml(p.name)}</td><td>${p.gender === 'male' ? 'hráč' : 'hráčka'}</td>
                <td>${escapeHtml(LEVELS[p.level] ?? p.level)}${p.protected ? ' (chráněná)' : ''}</td><td>${escapeHtml(p.pot)}${p.manual ? ' (ručně)' : ''}</td></tr>`,
            )
            .join('')}</tbody>
        </table>
      </details>
    </section>

    <section class="admin-card">
      <h2>Mimo losování</h2>
      ${
        ov.excluded.length
          ? `<ul class="admin-excluded">${ov.excluded
              .map((x) => `<li>${escapeHtml(x.name)} <span class="muted">– ${escapeHtml(x.reason)}</span></li>`)
              .join('')}</ul>`
          : '<p>Nikdo.</p>'
      }
    </section>

    <section class="admin-card admin-run">
      <h2>Losování</h2>
      ${
        ov.drawn_at
          ? `<p class="admin-done">Losování proběhlo v ${timeFmt.format(new Date(ov.drawn_at))}.</p>
             <p><a href="/#losovani">Otevřít veřejnou stránku</a></p>`
          : `<div class="admin-actions">
               <button type="button" class="btn btn-ghost" data-preview ${canDraw ? '' : 'disabled'}>Zkušební losování</button>
               <button type="button" class="btn" data-start ${canDraw ? '' : 'disabled'}>Spustit losování</button>
             </div>
             <div class="admin-confirm" hidden>
               <p><strong>Opravdu spustit ostré losování? Nejde vzít zpět.</strong>
                  Uvidí ho živě každý, kdo má web otevřený.</p>
               <div class="admin-actions">
                 <button type="button" class="btn" data-confirm>Ano, spustit</button>
                 <button type="button" class="btn btn-ghost" data-cancel>Zrušit</button>
               </div>
             </div>`
      }
      <p class="form-message" role="status" hidden></p>
    </section>

    <section class="admin-preview" hidden>
      <div class="admin-preview-head">
        <h2>Zkušební losování</h2>
        <p class="admin-preview-status" role="status"></p>
        <p class="muted">Vidíte ho jen vy, nic se neukládá.</p>
        <button type="button" class="btn btn-sm btn-ghost admin-sound" aria-pressed="false"></button>
      </div>
      <div class="admin-stage"></div>
    </section>`;

  const run = root.querySelector<HTMLElement>('.admin-run')!;
  const msg = run.querySelector<HTMLElement>('.form-message')!;
  const confirmBox = run.querySelector<HTMLElement>('.admin-confirm');
  const startBtn = run.querySelector<HTMLButtonElement>('[data-start]');
  const previewBtn = run.querySelector<HTMLButtonElement>('[data-preview]');

  previewBtn?.addEventListener('click', () => {
    // kliknutí = povolení zvuku v prohlížeči
    drawSound.unlock();
    playPreview(previewBtn, msg);
  });
  const soundBtn = root.querySelector<HTMLButtonElement>('.admin-sound')!;
  const renderSoundBtn = () => {
    soundBtn.textContent = drawSound.enabled ? 'Zvuk: zapnutý' : 'Zvuk: vypnutý';
    soundBtn.setAttribute('aria-pressed', String(drawSound.enabled));
  };
  soundBtn.addEventListener('click', () => {
    drawSound.setEnabled(!drawSound.enabled);
    drawSound.unlock();
    renderSoundBtn();
  });
  renderSoundBtn();
  startBtn?.addEventListener('click', () => {
    confirmBox!.hidden = false;
    startBtn.hidden = true;
    confirmBox!.querySelector<HTMLButtonElement>('[data-cancel]')!.focus();
  });
  confirmBox?.querySelector('[data-cancel]')!.addEventListener('click', () => {
    confirmBox.hidden = true;
    startBtn!.hidden = false;
    startBtn!.focus();
  });
  confirmBox?.querySelector('[data-confirm]')!.addEventListener('click', async (e) => {
    const btn = e.currentTarget as HTMLButtonElement;
    btn.disabled = true;
    let r: RpcResult;
    try {
      r = await rpc<RpcResult>('start_draw');
    } catch (err) {
      console.error(err);
      btn.disabled = false;
      showMsg(msg, 'Spuštění se nepodařilo (síť). Zkuste to znovu.', 'error');
      return;
    }
    if (r.code === 'ok') {
      renderDashboard(session);
      return;
    }
    btn.disabled = false;
    confirmBox.hidden = true;
    showMsg(msg, r.message, 'error');
    if (r.code === 'already_drawn') renderDashboard(session);
  });
}

let previewStage: ReturnType<typeof createDrawStage> | null = null;

async function playPreview(btn: HTMLButtonElement, msg: HTMLElement) {
  btn.disabled = true;
  msg.hidden = true;
  try {
    const [r, timingRes] = await Promise.all([
      rpc<RpcResult & { pot_a: string[]; pot_b: string[]; picks: { round: number; a: string; b: string }[] }>(
        'preview_draw',
      ),
      supabase.from('draw_timing').select('*').single(),
    ]);
    if (r.code !== 'ok') {
      showMsg(msg, r.message, 'error');
      return;
    }
    if (timingRes.error) throw timingRes.error;
    const wrap = root.querySelector<HTMLElement>('.admin-preview')!;
    const status = wrap.querySelector<HTMLElement>('.admin-preview-status')!;
    wrap.hidden = false;
    previewStage?.destroy();
    previewStage = createDrawStage(wrap.querySelector('.admin-stage')!, site.draw, () => Date.now(), {
      skipShowsAll: true,
      onSound: drawSound.play,
    });
    previewStage.onStatus((_, done) => {
      status.textContent = done ? 'Zkušební losování skončilo.' : 'Zkušební losování běží.';
    });
    previewStage.update({
      startedAt: Date.now(),
      timing: timingRes.data as DrawTiming,
      potA: r.pot_a,
      potB: r.pot_b,
      substitutes: [],
      teamCount: r.picks.length,
      picks: r.picks,
    });
    wrap.scrollIntoView({ behavior: matchMedia('(prefers-reduced-motion: reduce)').matches ? 'auto' : 'smooth' });
  } catch (err) {
    console.error(err);
    showMsg(msg, 'Zkušební losování se nepodařilo načíst.', 'error');
  } finally {
    btn.disabled = false;
  }
}

// ---------------------------------------------------------------------------

logoutBtn.addEventListener('click', async () => {
  await supabase.auth.signOut();
  previewStage?.destroy();
  renderLogin();
});

const { data } = await supabase.auth.getSession();
if (data.session) renderDashboard(data.session);
else renderLogin();
