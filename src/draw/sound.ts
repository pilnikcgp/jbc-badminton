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
const N = { C5: 523.25, E5: 659.25, G5: 783.99, C6: 1046.5, E6: 1318.5, G6: 1568, G4: 392 };

export function createDrawSound() {
  let ctx: AudioContext | null = null;
  let master: GainNode | null = null;
  let bus: GainNode | null = null;
  let enabled = readEnabled();

  function readEnabled() {
    try {
      return localStorage.getItem(STORAGE_KEY) !== 'off';
    } catch {
      return true;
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
      case 'fly': {
        // vzestupné arpeggio přes dobu přeletu pixelů
        const notes = [N.C5, N.E5, N.G5, N.C6, N.E6, N.G6];
        const step = Math.max(0.04, e.ms / 1000 / (notes.length + 1));
        notes.forEach((f, i) => blip(f, i * step, 0.07, { vol: 0.22 }));
        break;
      }
      case 'team':
        // krátký durový akord C–E–G
        [N.C5, N.E5, N.G5].forEach((f, i) => {
          blip(f, i * 0.015, 0.42, { type: 'triangle', vol: 0.32 });
          blip(f * 2, i * 0.015, 0.18, { vol: 0.1 });
        });
        break;
      case 'done': {
        // fanfára: G4 C5 E5 G5, pak držený C6 s akordem
        const seq = [N.G4, N.C5, N.E5, N.G5];
        seq.forEach((f, i) => blip(f, i * 0.12, 0.11, { vol: 0.32 }));
        const end = seq.length * 0.12;
        [N.C5, N.E5, N.G5, N.C6].forEach((f) => blip(f, end, 0.9, { type: 'triangle', vol: 0.24 }));
        blip(N.C6, end, 0.5, { vol: 0.12 });
        break;
      }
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
        localStorage.setItem(STORAGE_KEY, on ? 'on' : 'off');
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
