// Veřejná sekce „Losování týmů“: nahradí registraci po její uzávěrce.
//
// Průběh se počítá z času startu (server) a z odhaleného stavu v draw_public,
// takže všichni vidí totéž; obnovení stránky show nespustí znovu. Změnu stavu
// hlásí Realtime broadcast (jen signál, obsahu zprávy se nevěří), záloha
// kontroluje stav každých 10 s, během show se čte zhruba každou sekundu.
import { fetchDrawPublic, fetchServerOffset, type DrawPublic } from '../lib/api';
import { escapeHtml } from '../lib/format';
import { site } from '../config';
import { createDrawStage } from '../draw/stage';
import { createDrawSound } from '../draw/sound';

const t = site.draw;
const IDLE_POLL_MS = 10_000;
const SHOW_POLL_MS = 1_000;

/** Konec show (ms od startu): tahy + úvod skupin + přiřazení skupin. */
const showLength = (d: DrawPublic) =>
  d.countdown_ms + d.team_count * d.pick_ms + d.group_intro_ms + d.team_count * d.group_step_ms;

export function initDraw(root: HTMLElement) {
  root.hidden = false;
  root.innerHTML = `
    <div class="container">
      <div class="draw-head">
        <div>
          <h2 id="losovani-h">${escapeHtml(t.heading)}</h2>
          <p class="draw-status" role="status">${escapeHtml(t.scheduled)}</p>
        </div>
        <button type="button" class="btn btn-sm draw-sound" aria-pressed="false"></button>
      </div>
      <div class="draw-stage"></div>
    </div>`;

  const statusEl = root.querySelector<HTMLElement>('.draw-status')!;
  const soundBtn = root.querySelector<HTMLButtonElement>('.draw-sound')!;
  const sound = createDrawSound({ defaultOn: false, storageKey: 'jbc-draw-sound-web' });
  let offset = 0;
  const now = () => Date.now() + offset;
  const stage = createDrawStage(root.querySelector('.draw-stage')!, t, now, { onSound: sound.play });
  stage.onStatus((text) => {
    statusEl.textContent = text;
  });

  const renderSound = () => {
    soundBtn.textContent = sound.enabled ? t.soundOn : t.soundOff;
    soundBtn.setAttribute('aria-pressed', String(sound.enabled));
  };
  soundBtn.addEventListener('click', () => {
    sound.setEnabled(!sound.enabled);
    sound.unlock(); // kliknutí = povolení zvuku v prohlížeči
    renderSound();
  });
  renderSound();

  let timer: number | undefined;
  let loading = false;
  let started: string | null = null;
  let finished = false;

  const schedule = (ms: number) => {
    window.clearTimeout(timer);
    timer = window.setTimeout(load, ms);
  };

  async function load() {
    if (loading) return;
    loading = true;
    try {
      const d = await fetchDrawPublic();
      if (!d) {
        statusEl.textContent = t.scheduled;
        schedule(IDLE_POLL_MS);
        return;
      }
      if (d.started_at !== started) {
        // první načtení losování: srovnat hodiny se serverem
        offset = await fetchServerOffset().catch(() => 0);
        started = d.started_at;
      }
      stage.update({
        startedAt: Date.parse(d.started_at),
        timing: d,
        potA: d.pot_a,
        potB: d.pot_b,
        substitutes: d.substitutes,
        teamCount: d.team_count,
        picks: d.picks,
      });
      const left = Date.parse(d.started_at) + showLength(d) - now();
      const complete = d.picks.length === d.team_count && d.picks.every((p) => p.b && p.group);
      finished = left <= 0 && complete;
      // po skončení už nic nečteme; jinak každou sekundu (odhalují se tahy)
      if (!finished) schedule(SHOW_POLL_MS);
    } catch (err) {
      console.error('Losování se nepodařilo načíst', err);
      schedule(IDLE_POLL_MS);
    } finally {
      loading = false;
    }
  }

  load();
  subscribeRealtime(() => {
    if (!finished) load();
  });
}

/** Odběr signálu „losování začalo“. Když Realtime nejde, stačí pravidelná kontrola. */
async function subscribeRealtime(onSignal: () => void) {
  try {
    const { RealtimeClient } = await import('@supabase/realtime-js');
    const url = (import.meta.env.VITE_SUPABASE_URL as string).replace(/^http/, 'ws').replace(/\/$/, '');
    const key = import.meta.env.VITE_SUPABASE_ANON_KEY as string;
    const client = new RealtimeClient(`${url}/realtime/v1`, { params: { apikey: key } });
    client
      .channel('draw')
      .on('broadcast', { event: 'draw_started' }, () => onSignal()) // obsahu zprávy nevěříme
      .subscribe();
  } catch (err) {
    console.warn('Realtime nedostupný, stav se kontroluje pravidelně.', err);
  }
}
