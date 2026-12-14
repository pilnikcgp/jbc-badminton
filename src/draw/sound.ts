// 8bitové zvuky losování, generované v prohlížeči (Web Audio API), bez souborů.
//
// Prohlížeč pustí zvuk až po kliknutí návštěvníka: unlock() volejte z obsluhy
// kliknutí. Zvuky se plánují dopředu podle časování animace, takže sedí
// s válci i při zpoždění vykreslování.

export type DrawSoundEvent =
  | { type: 'countdown'; n: number }
  | { type: 'spin'; reel: 'A' | 'B'; ms: number; steps: number }
  | { type: 'fly'; ms: number }
  | { type: 'team' }
  | { type: 'groupsIntro'; ms: number }
  | { type: 'groupFly'; ms: number }
  | { type: 'group'; group: number }
  | { type: 'done' }
  | { type: 'silence' };

const STORAGE_KEY = 'jbc-draw-sound';

// cubic-bezier(.12,.62,.14,1) z animace válce: x = čas, y = posun pásu
const BEZIER = { x1: 0.12, y1: 0.62, x2: 0.14, y2: 1 };

/** Časy (0–1 délky točení), kdy pás válce posune o další jméno. */
function tickTimes(steps: number) {
  const { x1, y1, x2, y2 } = BEZIER;
  const at = (s: number, a: number, b: number) => 3 * (1 - s) ** 2 * s * a + 3 * (1 - s) * s ** 2 * b + s ** 3;
  const times: number[] = [];
  let k = 1;
  for (let i = 1; i <= 2000 && k <= steps; i++) {
    const s = i / 2000;
    while (k <= steps && at(s, y1, y2) >= k / steps) {
      times.push(at(s, x1, x2));
      k++;
    }
  }
  return times;
}

// tóny (Hz)
const N = {
  C3: 130.81, C4: 261.63, G4: 392, A4: 440, B4: 493.88,
  C5: 523.25, D5: 587.33, E5: 659.25, F5: 698.46, G5: 783.99,
  C6: 1046.5, E6: 1318.5, G6: 1568,
};

/**
 * `defaultOn`: výchozí stav, dokud návštěvník nic nezvolil (admin zapnuto,
 * veřejný web vypnuto). `storageKey` odděluje volbu na webu a v adminu.
 */
export function createDrawSound(opts: { defaultOn?: boolean; storageKey?: string } = {}) {
  const defaultOn = opts.defaultOn ?? true;
  const key = opts.storageKey ?? STORAGE_KEY;
  let ctx: AudioContext | null = null;
  let master: GainNode | null = null;
  let bus: GainNode | null = null;
  let enabled = readEnabled();
  let lastFanfare = -Infinity;

  function readEnabled() {
    try {
      const v = localStorage.getItem(key);
      return v === null ? defaultOn : v === 'on';
    } catch {
      return defaultOn;
    }
  }

  function ensure() {
    if (!ctx) {
      const AC = window.AudioContext ?? (window as unknown as { webkitAudioContext: typeof AudioContext }).webkitAudioContext;
      if (!AC) return null;
      ctx = new AC();
      const comp = ctx.createDynamicsCompressor();
      master = ctx.createGain();
      master.gain.value = 0.22;
      master.connect(comp).connect(ctx.destination);
    }
    if (!bus) {
      bus = ctx.createGain();
      bus.connect(master!);
    }
    return ctx;
  }

  /** Jeden tón: obdélník/trojúhelník s rychlým náběhem a doznivem. */
  function blip(
    freq: number,
    when: number,
    dur: number,
    opt: { type?: OscillatorType; vol?: number; slideTo?: number } = {},
  ) {
    const c = ctx!;
    const t = c.currentTime + Math.max(0, when);
    const osc = c.createOscillator();
    const g = c.createGain();
    osc.type = opt.type ?? 'square';
    osc.frequency.setValueAtTime(freq, t);
    if (opt.slideTo) osc.frequency.exponentialRampToValueAtTime(opt.slideTo, t + dur);
    const vol = opt.vol ?? 0.5;
    g.gain.setValueAtTime(0.0001, t);
    g.gain.exponentialRampToValueAtTime(vol, t + 0.004);
    g.gain.exponentialRampToValueAtTime(0.0001, t + dur);
    osc.connect(g).connect(bus!);
    osc.start(t);
    osc.stop(t + dur + 0.02);
  }

  /** „Žesťový“ 8bit tón: obdélník + pila mírně rozladěné, filtr se otevře při náběhu. */
  function brass(freq: number, when: number, dur: number, vol = 0.3) {
    const c = ctx!;
    const t = c.currentTime + Math.max(0, when);
    const g = c.createGain();
    const lp = c.createBiquadFilter();
    lp.type = 'lowpass';
    lp.frequency.setValueAtTime(500, t);
    lp.frequency.exponentialRampToValueAtTime(4200, t + 0.05);
    lp.frequency.exponentialRampToValueAtTime(1800, t + Math.max(0.08, dur));
    g.gain.setValueAtTime(0.0001, t);
    g.gain.exponentialRampToValueAtTime(vol, t + 0.02);
    g.gain.setValueAtTime(vol, t + Math.max(0.03, dur - 0.1));
    g.gain.exponentialRampToValueAtTime(0.0001, t + dur + 0.12);
    lp.connect(g).connect(bus!);
    for (const [type, detune] of [['square', -6], ['sawtooth', 7]] as [OscillatorType, number][]) {
      const o = c.createOscillator();
      o.type = type;
      o.frequency.setValueAtTime(freq, t);
      o.detune.setValueAtTime(detune, t);
      o.connect(lp);
      o.start(t);
      o.stop(t + dur + 0.15);
    }
  }

  /** Činel: bílý šum přes horní propust s doznivem. */
  function crash(when: number, dur: number, vol = 0.25) {
    const c = ctx!;
    const t = c.currentTime + Math.max(0, when);
    const len = Math.ceil(c.sampleRate * dur);
    const buf = c.createBuffer(1, len, c.sampleRate);
    const ch = buf.getChannelData(0);
    for (let i = 0; i < len; i++) ch[i] = Math.random() * 2 - 1;
    const src = c.createBufferSource();
    src.buffer = buf;
    const hp = c.createBiquadFilter();
    hp.type = 'highpass';
    hp.frequency.value = 4500;
    const g = c.createGain();
    g.gain.setValueAtTime(vol, t);
    g.gain.exponentialRampToValueAtTime(0.0001, t + dur);
    src.connect(hp).connect(g).connect(bus!);
    src.start(t);
    src.stop(t + dur);
  }

  /** Malý buben: krátký šum přes pásmovou propust. */
  function snare(when: number, dur: number, vol: number) {
    const c = ctx!;
    const t = c.currentTime + Math.max(0, when);
    const len = Math.ceil(c.sampleRate * dur);
    const buf = c.createBuffer(1, len, c.sampleRate);
    const ch = buf.getChannelData(0);
    for (let i = 0; i < len; i++) ch[i] = Math.random() * 2 - 1;
    const src = c.createBufferSource();
    src.buffer = buf;
    const bp = c.createBiquadFilter();
    bp.type = 'bandpass';
    bp.frequency.value = 1800;
    const g = c.createGain();
    g.gain.setValueAtTime(vol, t);
    g.gain.exponentialRampToValueAtTime(0.0001, t + dur);
    src.connect(bp).connect(g).connect(bus!);
    src.start(t);
    src.stop(t + dur);
  }

  const chord = (notes: number[], when: number, dur: number, vol: number) =>
    notes.forEach((f) => brass(f, when, dur, vol / Math.sqrt(notes.length)));

  /**
   * Velká fanfára: tři nástupní tóny, úder akordu přesně v `hit` (s), pak
   * kadence F–G–C a držený závěrečný akord s činelem. `big` = delší závěr.
   */
  function fanfare(hit: number, big = false) {
    lastFanfare = ctx!.currentTime + hit;
    [0.42, 0.28, 0.14].forEach((d) => hit - d >= 0 && brass(N.G4, hit - d, 0.09, 0.28));
    chord([N.C4, N.C5, N.E5, N.G5], hit, 0.5, 0.55);
    blip(N.C3, hit, 0.6, { type: 'triangle', vol: 0.5 });
    crash(hit, 0.9, 0.22);
    chord([N.A4, N.C5, N.F5], hit + 0.6, 0.16, 0.45);
    chord([N.B4, N.D5, N.G5], hit + 0.8, 0.16, 0.45);
    const end = hit + 1.0;
    const hold = big ? 2.2 : 1.2;
    chord([N.C5, N.E5, N.G5, N.C6, N.E6], end, hold, 0.6);
    blip(N.C3, end, hold, { type: 'triangle', vol: 0.5 });
    crash(end, big ? 1.8 : 1.1, 0.26);
    if (big) {
      // závěrečná ozdoba nahoru
      [N.C6, N.E6, N.G6].forEach((f, i) => blip(f, end + hold * 0.45 + i * 0.07, 0.12, { vol: 0.16 }));
    }
  }

  function play(e: DrawSoundEvent) {
    if (e.type === 'silence') {
      // zrušit vše naplánované: odpojit sběrnici a začít s novou
      bus?.disconnect();
      bus = null;
      return;
    }
    if (!enabled || !ensure()) return;
    switch (e.type) {
      case 'countdown':
        blip(e.n === 1 ? N.G5 : N.C5, 0, e.n === 1 ? 0.22 : 0.14, { vol: 0.45 });
        break;
      case 'spin': {
        // cvakání zpomaluje s válcem; válec B o kus níž, ať se dají rozlišit
        const base = e.reel === 'A' ? 1900 : 1500;
        const sec = e.ms / 1000;
        for (const x of tickTimes(e.steps)) blip(base, x * sec, 0.018, { vol: 0.16 });
        // zastavení na jménu: „ťuk“ + tón
        blip(220, sec, 0.09, { type: 'triangle', vol: 0.6, slideTo: 90 });
        blip(e.reel === 'A' ? N.E5 : N.G5, sec + 0.02, 0.16, { vol: 0.32 });
        break;
      }
      case 'fly':
        // velká fanfára: úder akordu ve chvíli, kdy pixely dopadnou do karty
        fanfare(e.ms / 1000);
        break;
      case 'team':
        // bez animací (není přelet): fanfára rovnou; jinak už zní z přeletu
        if (ctx!.currentTime - lastFanfare > 1.5) fanfare(0);
        break;
      case 'groupsIntro': {
        // vír malého bubnu, který zrychluje a sílí až do první skupiny
        const sec = e.ms / 1000;
        let t = 0;
        let gap = 0.12;
        while (t < sec - 0.05) {
          snare(t, 0.06, 0.08 + 0.22 * (t / sec));
          t += gap;
          gap = Math.max(0.035, gap * 0.93);
        }
        break;
      }
      case 'groupFly':
        // rychlé „fíí“ nahoru během přeletu do skupiny
        blip(N.C5, 0, Math.max(0.12, e.ms / 1000), { type: 'square', vol: 0.12, slideTo: N.C6 });
        break;
      case 'group': {
        // zařazení: skupina 1 = C–G, skupina 2 = E–C (o kus výš), krátký úder
        const [x, y] = e.group === 1 ? [N.C5, N.G5] : [N.E5, N.C6];
        brass(x, 0, 0.1, 0.3);
        brass(y, 0.11, 0.28, 0.34);
        snare(0.11, 0.12, 0.2);
        break;
      }
      case 'done':
        // konec losování: delší fanfára s ozdobou
        fanfare(0.3, true);
        break;
    }
  }

  return {
    play,
    get enabled() {
      return enabled;
    },
    setEnabled(on: boolean) {
      enabled = on;
      try {
        localStorage.setItem(key, on ? 'on' : 'off');
      } catch {
        /* bez úložiště jen pro tuto návštěvu */
      }
      if (!on) play({ type: 'silence' });
    },
    /** Volat z kliknutí: prohlížeč pak dovolí přehrávat. */
    unlock() {
      if (!enabled) return;
      const c = ensure();
      if (c && c.state === 'suspended') c.resume();
    },
    destroy() {
      play({ type: 'silence' });
    },
  };
}
