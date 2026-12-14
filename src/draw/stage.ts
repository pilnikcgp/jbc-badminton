// Losovací automat (vzhled a pohyb podle prototypu losovani-prototyp.html).
//
// Komponenta nic nelosuje: jen přehrává tahy, které dostane. Průběh se počítá
// z času (startedAt + časování), takže všichni diváci vidí totéž a kdo se
// připojí uprostřed, má hotové tahy rovnou vyplněné. Používá ji veřejná sekce
// (ostré losování) i admin (zkušební losování).
import './stage.css';
import { escapeHtml } from '../lib/format';
import type { DrawSoundEvent } from './sound';

export interface DrawTiming {
  countdown_ms: number;
  spin_a_ms: number;
  gap_ms: number;
  spin_b_ms: number;
  fly_ms: number;
  hold_ms: number;
}

export interface DrawPick {
  round: number;
  a: string;
  /** null = jméno z koše B ještě není odhalené */
  b: string | null;
}

export interface DrawData {
  /** Začátek losování v čase, který vrací `now()` (ms). */
  startedAt: number;
  timing: DrawTiming;
  potA: string[];
  potB: string[];
  substitutes: string[];
  teamCount: number;
  /** Zatím odhalené tahy. */
  picks: DrawPick[];
}

export interface DrawTexts {
  heading: string;
  running: string;
  /** {count} = počet týmů */
  done: string;
  potsEmpty: string;
  machine: string;
  reelA: string;
  reelB: string;
  waitingMachine: string;
  skip: string;
  teamsHeading: string;
  team: string;
  teamWaiting: string;
  substitute: string;
  substitutes: string;
}

type Sub = 'spinA' | 'gap' | 'spinB' | 'fly' | 'hold';

const COLORS = ['#FFD880', '#80D888', '#FF92BF', '#FF8D80', '#88C9FF'];
const pickMs = (t: DrawTiming) => t.spin_a_ms + t.gap_ms + t.spin_b_ms + t.fly_ms + t.hold_ms;

/** Kde v průběhu losování jsme v čase `now`. */
export function drawPhase(d: Pick<DrawData, 'startedAt' | 'timing' | 'teamCount'>, now: number) {
  const t = d.timing;
  const e = now - d.startedAt;
  if (e < 0) return { kind: 'before' as const };
  if (e < t.countdown_ms) {
    return { kind: 'countdown' as const, left: Math.ceil((t.countdown_ms - e) / 1000) };
  }
  const p = pickMs(t);
  const round = Math.floor((e - t.countdown_ms) / p) + 1;
  if (round > d.teamCount) return { kind: 'done' as const };
  let within = e - t.countdown_ms - (round - 1) * p;
  const parts: [Sub, number][] = [
    ['spinA', t.spin_a_ms],
    ['gap', t.gap_ms],
    ['spinB', t.spin_b_ms],
    ['fly', t.fly_ms],
    ['hold', t.hold_ms],
  ];
  for (const [sub, len] of parts) {
    if (within < len) return { kind: 'pick' as const, round, sub, within, left: len - within };
    within -= len;
  }
  return { kind: 'pick' as const, round, sub: 'hold' as Sub, within: 0, left: 0 };
}

export function createDrawStage(
  root: HTMLElement,
  texts: DrawTexts,
  now: () => number,
  /** Zkušební los: všechny tahy jsou známé předem, přeskočení ukáže rovnou výsledek. */
  opts: {
    skipShowsAll?: boolean;
    /** Zvuky (8bit): komponenta jen hlásí okamžiky, přehrává volající. */
    onSound?: (e: DrawSoundEvent) => void;
  } = {},
) {
  const sound = (e: DrawSoundEvent) => opts.onSound?.(e);
  let lastCountdown = 0;
  const reduce = matchMedia('(prefers-reduced-motion: reduce)');
  root.innerHTML = `
    <div class="ds-stage">
      <div class="ds-pot ds-pot-a">
        <h3>Koš A</h3>
        <ul class="ds-chips" data-pot="A"></ul>
      </div>
      <div class="ds-machine">
        <div class="ds-machine-head">
          <h3>${escapeHtml(texts.machine)}</h3>
          <span class="ds-round" aria-hidden="true"></span>
        </div>
        <div class="ds-reels" aria-hidden="true">
          <div>
            <div class="ds-reel-label">${escapeHtml(texts.reelA)}</div>
            <div class="ds-reel ds-reel-a"><div class="ds-strip"><div>?</div></div></div>
          </div>
          <div class="ds-plus">+</div>
          <div>
            <div class="ds-reel-label">${escapeHtml(texts.reelB)}</div>
            <div class="ds-reel ds-reel-b"><div class="ds-strip"><div>?</div></div></div>
          </div>
        </div>
        <p class="ds-live" aria-live="polite"></p>
        <div class="ds-skip-row"><button class="ds-skip" type="button" hidden>${escapeHtml(texts.skip)}</button></div>
        <div class="ds-countdown" hidden aria-hidden="true"></div>
      </div>
      <div class="ds-pot ds-pot-b">
        <h3>Koš B</h3>
        <ul class="ds-chips" data-pot="B"></ul>
      </div>
    </div>
    <div class="ds-results">
      <h3 class="ds-results-h">${escapeHtml(texts.teamsHeading)}</h3>
      <ol class="ds-teams"></ol>
      <p class="ds-substitutes" hidden></p>
    </div>`;

  const $ = <T extends HTMLElement>(sel: string) => root.querySelector<T>(sel)!;
  const potAEl = $('.ds-chips[data-pot="A"]');
  const potBEl = $('.ds-chips[data-pot="B"]');
  const stripA = $('.ds-reel-a .ds-strip');
  const stripB = $('.ds-reel-b .ds-strip');
  const roundEl = $('.ds-round');
  const liveEl = $('.ds-live');
  const skipBtn = $<HTMLButtonElement>('.ds-skip');
  const countdownEl = $('.ds-countdown');
  const teamsEl = $('.ds-teams');
  const subsEl = $('.ds-substitutes');

  let data: DrawData | null = null;
  let skipped = false;
  let timer: number | undefined;
  let entered = '';
  let spunA = 0;
  let spunB = 0;
  const filled = new Set<number>();
  let statusCb: (text: string, done: boolean) => void = () => {};

  const announce = (text: string) => {
    if (liveEl.textContent !== text) liveEl.textContent = text;
  };

  const chip = (name: string) =>
    root.querySelector<HTMLElement>(`.ds-chips li[data-n="${CSS.escape(name)}"]`);

  function renderPots(a: string[], b: string[]) {
    const li = (n: string) => `<li data-n="${escapeHtml(n)}">${escapeHtml(n)}</li>`;
    const empty = `<li class="ds-empty">${escapeHtml(texts.potsEmpty)}</li>`;
    potAEl.innerHTML = a.length ? a.map(li).join('') : empty;
    potBEl.innerHTML = b.length ? b.map(li).join('') : empty;
  }

  function renderTeams(count: number) {
    teamsEl.innerHTML = Array.from(
      { length: count },
      (_, i) => `<li class="ds-team" data-round="${i + 1}">
          <div class="ds-t">${escapeHtml(texts.team.replace('{n}', String(i + 1)))}</div>
          <div class="ds-wait">${escapeHtml(texts.teamWaiting)}</div>
        </li>`,
    ).join('');
  }

  function setReel(strip: HTMLElement, name: string) {
    strip.getAnimations().forEach((a) => a.cancel());
    strip.style.transform = '';
    strip.innerHTML = `<div>${escapeHtml(name)}</div>`;
  }

  function spinReel(strip: HTMLElement, pool: string[], target: string, ms: number) {
    const reel = strip === stripA ? 'A' : 'B';
    if (ms < 250 || !pool.length) {
      setReel(strip, target);
      sound({ type: 'spin', reel, ms: 0, steps: 0 });
      return;
    }
    const items: string[] = [];
    const n = Math.max(8, Math.round(26 * Math.min(1, ms / 2600)));
    for (let i = 0; i < n; i++) items.push(pool[Math.floor(Math.random() * pool.length)]);
    items.push(target);
    strip.getAnimations().forEach((a) => a.cancel());
    strip.innerHTML = items.map((x) => `<div>${escapeHtml(x)}</div>`).join('');
    const h = (strip.firstElementChild as HTMLElement).offsetHeight;
    strip.animate([{ transform: 'translateY(0)' }, { transform: `translateY(-${(items.length - 1) * h}px)` }], {
      duration: ms,
      easing: 'cubic-bezier(.12,.62,.14,1)',
      fill: 'forwards',
    });
    sound({ type: 'spin', reel, ms, steps: items.length - 1 });
  }

  function flyPixels(round: number, ms: number) {
    if (reduce.matches || ms < 200) return;
    sound({ type: 'fly', ms });
    const toEl = teamsEl.querySelector<HTMLElement>(`[data-round="${round}"]`);
    if (!toEl) return;
    const to = toEl.getBoundingClientRect();
    const color = COLORS[(round - 1) % COLORS.length];
    [stripA.parentElement!, stripB.parentElement!].forEach((from, k) => {
      const r = from.getBoundingClientRect();
      for (let i = 0; i < 7; i++) {
        const sq = document.createElement('div');
        sq.className = 'ds-fly';
        sq.style.background = i % 2 ? color : COLORS[(i + k) % COLORS.length];
        const x0 = r.left + Math.random() * Math.max(0, r.width - 14);
        const y0 = r.top + Math.random() * Math.max(0, r.height - 14);
        const x1 = to.left + Math.random() * Math.max(0, to.width - 14);
        const y1 = to.top + Math.random() * Math.max(0, to.height - 14);
        sq.style.left = `${x0}px`;
        sq.style.top = `${y0}px`;
        document.body.appendChild(sq);
        const dur = Math.max(150, ms * 0.72 - i * 35 + Math.random() * ms * 0.2);
        sq.animate(
          [
            { transform: 'translate(0,0) scale(1)', opacity: 1 },
            { transform: `translate(${x1 - x0}px,${y1 - y0}px) scale(.6)`, opacity: 0.9 },
          ],
          { duration: dur, delay: i * 35, easing: 'cubic-bezier(.5,0,.2,1)', fill: 'forwards' },
        ).finished.then(() => sq.remove(), () => sq.remove());
      }
    });
  }

  function markPicking(name: string) {
    chip(name)?.classList.add('ds-picking');
  }

  /** `withSound`: tým se právě vylosoval (ne doplnění hotových tahů). */
  function fillTeam(p: DrawPick, animate: boolean, withSound = false) {
    if (!p.b || filled.has(p.round)) return;
    filled.add(p.round);
    if (withSound && !skipped) sound({ type: 'team' });
    const el = teamsEl.querySelector<HTMLElement>(`[data-round="${p.round}"]`);
    if (el) {
      el.style.setProperty('--c', COLORS[(p.round - 1) % COLORS.length]);
      el.classList.add('ds-filled');
      el.innerHTML = `<div class="ds-t">${escapeHtml(texts.team.replace('{n}', String(p.round)))}</div>
        <div class="ds-names"><span>${escapeHtml(p.a)}</span><span>${escapeHtml(p.b)}</span></div>`;
      if (animate && !reduce.matches) {
        el.classList.remove('ds-pop');
        void el.offsetWidth;
        el.classList.add('ds-pop');
      }
    }
    for (const n of [p.a, p.b]) {
      const c = chip(n);
      c?.classList.remove('ds-picking');
      c?.classList.add('ds-drawn');
    }
    announce(`${texts.team.replace('{n}', String(p.round))}: ${p.a} a ${p.b}`);
  }

  /** Jména, která se v tahu `round` ještě dají vytáhnout (pro točení válců). */
  function pools(round: number) {
    const done = data!.picks.filter((p) => p.round < round);
    const usedA = new Set(done.map((p) => p.a));
    const usedB = new Set(done.map((p) => p.b));
    return {
      a: data!.potA.filter((n) => !usedA.has(n)),
      b: data!.potB.filter((n) => !usedB.has(n)),
    };
  }

  function tick() {
    if (!data) return;
    const ph = drawPhase(data, now());
    const total = data.teamCount;

    if (ph.kind === 'before') return;

    if (ph.kind === 'countdown' && !(skipped && opts.skipShowsAll)) {
      statusCb(texts.running, false);
      skipBtn.hidden = false;
      if (!reduce.matches && !skipped) {
        countdownEl.hidden = false;
        countdownEl.textContent = String(ph.left);
        if (ph.left !== lastCountdown) sound({ type: 'countdown', n: ph.left });
        lastCountdown = ph.left;
      }
      return;
    }
    countdownEl.hidden = true;

    if (ph.kind === 'done' || (skipped && opts.skipShowsAll)) {
      data.picks.forEach((p) => fillTeam(p, false));
      if (data.picks.length >= total && data.picks.every((p) => p.b)) {
        const last = data.picks[data.picks.length - 1];
        if (last && entered !== 'done') {
          setReel(stripA, last.a);
          setReel(stripB, last.b ?? '');
          roundEl.textContent = `Tah ${total} / ${total}`;
          announce(texts.done.replace('{count}', String(total)));
          // fanfára jen divákům, kteří losování sledovali (ne při načtení hotového)
          if (!skipped && ph.kind === 'done' && entered.includes(':')) sound({ type: 'done' });
          entered = 'done';
        }
        skipBtn.hidden = true;
        statusCb(texts.done.replace('{count}', String(total)), true);
        stop();
      }
      return;
    }
    if (ph.kind !== 'pick') return;

    statusCb(texts.running, false);
    skipBtn.hidden = skipped;
    roundEl.textContent = `Tah ${ph.round} / ${total}`;

    // hotové tahy (i při připojení uprostřed) rovnou vyplnit
    data.picks.filter((p) => p.round < ph.round).forEach((p) => fillTeam(p, false));
    const cur = data.picks.find((p) => p.round === ph.round);

    if (skipped || reduce.matches) {
      // bez animací: odhalené tahy jen vyplnit
      if (cur?.b && (ph.sub === 'fly' || ph.sub === 'hold' || ph.sub === 'spinB')) {
        if (ph.sub !== 'spinB') fillTeam(cur, false, reduce.matches);
        setReel(stripA, cur.a);
        setReel(stripB, ph.sub === 'spinB' ? '' : cur.b);
      } else if (cur && ph.sub !== 'spinA') {
        setReel(stripA, cur.a);
      }
      return;
    }

    const key = `${ph.round}:${ph.sub}`;
    const firstTime = entered !== key;
    entered = key;
    const pool = pools(ph.round);

    switch (ph.sub) {
      case 'spinA':
        if (firstTime) {
          setReel(stripB, '');
          announce(`Tah ${ph.round}: točí se koš A…`);
        }
        if (cur && spunA !== ph.round) {
          spunA = ph.round;
          spinReel(stripA, pool.a, cur.a, ph.left);
        }
        break;
      case 'gap':
        if (cur && firstTime) {
          if (spunA !== ph.round) setReel(stripA, cur.a);
          spunA = ph.round;
          markPicking(cur.a);
          announce(`${cur.a} a… točí se koš B`);
        }
        break;
      case 'spinB':
        if (cur && firstTime && spunA !== ph.round) {
          spunA = ph.round;
          setReel(stripA, cur.a);
          markPicking(cur.a);
        }
        if (cur?.b && spunB !== ph.round) {
          spunB = ph.round;
          spinReel(stripB, pool.b, cur.b, ph.left);
        }
        break;
      case 'fly':
        if (cur?.b && firstTime) {
          if (spunB !== ph.round) setReel(stripB, cur.b);
          spunB = ph.round;
          markPicking(cur.b);
          flyPixels(ph.round, ph.left);
        }
        break;
      case 'hold':
        if (cur?.b) {
          if (spunB !== ph.round) {
            spunB = ph.round;
            setReel(stripA, cur.a);
            setReel(stripB, cur.b);
          }
          fillTeam(cur, firstTime, firstTime);
        }
        break;
    }
  }

  function start() {
    stop();
    timer = window.setInterval(tick, 100);
    tick();
  }

  function stop() {
    if (timer !== undefined) window.clearInterval(timer);
    timer = undefined;
  }

  skipBtn.addEventListener('click', () => {
    skipped = true;
    sound({ type: 'silence' });
    document.querySelectorAll('.ds-fly').forEach((e) => e.remove());
    countdownEl.hidden = true;
    root.querySelectorAll('.ds-picking').forEach((e) => e.classList.remove('ds-picking'));
    tick();
  });

  // výchozí stav: prázdné koše a automat
  renderPots([], []);
  renderTeams(0);
  liveEl.textContent = texts.waitingMachine;
  roundEl.textContent = 'Tah – / –';

  return {
    /** Stav před startem (prázdné koše, automat čeká). */
    reset() {
      stop();
      sound({ type: 'silence' });
      lastCountdown = 0;
      data = null;
      skipped = false;
      entered = '';
      spunA = spunB = 0;
      filled.clear();
      renderPots([], []);
      renderTeams(0);
      setReel(stripA, '?');
      setReel(stripB, '?');
      roundEl.textContent = 'Tah – / –';
      liveEl.textContent = texts.waitingMachine;
      skipBtn.hidden = true;
      countdownEl.hidden = true;
      subsEl.hidden = true;
    },
    /** Nová data (při prvním volání postaví koše a karty, pak jen doplňuje tahy). */
    update(next: DrawData) {
      const fresh = !data || data.startedAt !== next.startedAt;
      data = next;
      if (fresh) {
        skipped = false;
        entered = '';
        spunA = spunB = 0;
        lastCountdown = 0;
        filled.clear();
        sound({ type: 'silence' });
        renderPots(next.potA, next.potB);
        renderTeams(next.teamCount);
        setReel(stripA, '?');
        setReel(stripB, '?');
        subsEl.hidden = !next.substitutes.length;
        subsEl.textContent = next.substitutes.length
          ? `${next.substitutes.length > 1 ? texts.substitutes : texts.substitute}: ${next.substitutes.join(', ')}`
          : '';
        start();
      } else if (timer === undefined) {
        tick();
      }
    },
    onStatus(cb: (text: string, done: boolean) => void) {
      statusCb = cb;
    },
    destroy() {
      stop();
      sound({ type: 'silence' });
    },
  };
}
