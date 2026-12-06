// Synthesises cue effects and mixes them over score.wav -> film/out/audio.wav
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import {
  SR, N, mtof, clamp, dbToLin, rng, Biquad, filterBuf, reverb, softLimiter, peakOf,
  readWav, writeWav, chordRoot, hitSound,
} from './lib.mjs';

// ------------------------------------------------------------ tuning
/** Effect peak level in dB relative to the score's peak. */
const LEVEL_DB = { tick: -10, snap: -7, whoosh: -9, tab: -9, rise: -8, hit: -3, chime: -8 };
/** Reverb send (linear, relative to the effect) per kind. */
const SEND = { tick: 0.1, snap: 0.2, whoosh: 0.15, tab: 0.3, rise: 0.2, hit: 0.5, chime: 0.5 };
const LIMIT_CEIL_DB = -2.0;
const TAB_STEPS = [0, 1, 3, 5, 7, 8]; // A Bb C D E F: diatonic to Dm and F major
const TAB_BASE = 81; // A5

const here = path.dirname(fileURLToPath(import.meta.url));
const filmDir = path.resolve(here, '..');
const outDir = path.join(filmDir, 'out');
const rnd = rng(777);
const pan2 = (p) => { const a = ((clamp(p, -1, 1) + 1) * Math.PI) / 4; return [Math.cos(a), Math.sin(a)]; };
const mono = (len) => new Float32Array(len);
const noise = (len) => { const b = mono(len); for (let i = 0; i < len; i++) b[i] = rnd() * 2 - 1; return b; };
const centre = (m) => ({ L: m, R: Float32Array.from(m) });

/** Sum of exponentially decaying partials: [ratio, amp, tau]. */
function modal(f, len, partials) {
  const b = mono(len);
  for (const [r, a, tau] of partials) {
    const w = (2 * Math.PI * f * r) / SR;
    if (f * r > SR * 0.45) continue;
    for (let i = 0; i < len; i++) b[i] += a * Math.exp(-i / SR / tau) * Math.sin(w * i) * (1 - Math.exp(-i / SR / 0.0006));
  }
  return b;
}

const synth = {
  tick({ step = 0 }) {
    const f = mtof(74 + [0, 2, 3, 5, 7, 8][clamp(step, 0, 5)]);
    const len = Math.round(0.16 * SR), m = modal(f, len, [[1, 1, 0.018], [2.76, 0.45, 0.01], [5.4, 0.15, 0.005]]);
    const c = noise(len); filterBuf(c, 'bp', 3500, 2);
    for (let i = 0; i < len; i++) m[i] += c[i] * Math.exp(-i / SR / 0.002) * 0.5;
    return centre(m);
  },
  snap({ t }) {
    const len = Math.round(0.4 * SR), root = mtof(chordRoot(t)), m = mono(len);
    const click = noise(len); filterBuf(click, 'hp', 2200);
    const ring = noise(len); filterBuf(ring, 'bp', 1800, 3);
    let ph = 0, ph2 = 0;
    for (let i = 0; i < len; i++) {
      const s = i / SR;
      ph += (2 * Math.PI * root * 2 * (1 + 0.6 * Math.exp(-s / 0.02))) / SR;
      ph2 += (2 * Math.PI * root) / SR;
      m[i] = click[i] * Math.exp(-s / 0.003) * 0.7 + ring[i] * Math.exp(-s / 0.012) * 0.9
        + Math.sin(ph) * Math.exp(-s / 0.07) * (1 - Math.exp(-s / 0.002)) * 0.9
        + Math.sin(ph2) * Math.exp(-s / 0.12) * 0.35 * (1 - Math.exp(-s / 0.003));
    }
    return centre(m);
  },
  whoosh({ dir = 1, dur = 0.6 }) {
    const len = Math.round(dur * SR), n = noise(len), L = mono(len), R = mono(len);
    const bq = new Biquad('bp', 500, 0.9);
    for (let i = 0; i < len; i++) {
      const p = i / len, bell = Math.sin(Math.PI * p);
      if (i % 32 === 0) bq.set('bp', 500 * 8 ** bell, 0.9);
      const s = bq.process(n[i]) * bell ** 1.6;
      const [gl, gr] = pan2((dir >= 0 ? 1 : -1) * (p * 1.6 - 0.8));
      L[i] = s * gl; R[i] = s * gr;
    }
    return { L, R };
  },
  tab({ step = 0 }) {
    const f = mtof(TAB_BASE + TAB_STEPS[clamp(Math.round(step), 0, 5)]);
    const len = Math.round(0.35 * SR);
    return centre(modal(f, len, [[1, 1, 0.07], [2.32, 0.4, 0.045], [4.25, 0.18, 0.025], [6.8, 0.06, 0.012]]));
  },
  rise({ dur = 2 }) {
    const len = Math.round(dur * SR), n = noise(len), L = mono(len), R = mono(len);
    const bq = new Biquad('bp', 300, 1.4);
    let ph = 0;
    for (let i = 0; i < len; i++) {
      const p = i / len, g = p ** 2 * Math.min(1, (len - i) / (0.02 * SR));
      if (i % 48 === 0) bq.set('bp', 300 * (7000 / 300) ** p, 1.4);
      ph += (2 * Math.PI * 293.66 * 2 ** p) / SR;
      const s = (bq.process(n[i]) * 0.5 + Math.sin(ph) * 0.4) * g;
      L[i] = s * (1 - 0.3 * p); R[i] = s * (0.7 + 0.3 * p);
    }
    return { L, R };
  },
  hit({ t }) { return hitSound(chordRoot(t) - 12, rnd); },
  chime() {
    const len = Math.round(2.2 * SR), L = mono(len), R = mono(len);
    [[81, 0, -0.25], [86, 0.14, 0.25]].forEach(([m, dt, pan]) => {
      const part = modal(mtof(m), len, [[1, 1, 0.9], [2, 0.35, 0.6], [2.76, 0.2, 0.35], [5.4, 0.08, 0.15]]);
      const [gl, gr] = pan2(pan), o = Math.round(dt * SR);
      for (let i = 0; i + o < len; i++) { L[i + o] += part[i] * gl; R[i + o] += part[i] * gr; }
    });
    return { L, R };
  },
};

// ------------------------------------------------------------- run
const cuePath = [path.join(filmDir, 'cues.json'), path.join(here, 'cues.example.json')].find((p) => fs.existsSync(p));
const cues = JSON.parse(fs.readFileSync(cuePath, 'utf8')).cues;
console.log(`cues: ${cues.length} from ${cuePath}`);

const score = readWav(path.join(outDir, 'score.wav'));
const scorePeak = peakOf(score.L, score.R);
const dryL = new Float32Array(N), dryR = new Float32Array(N), sendL = new Float32Array(N), sendR = new Float32Array(N);

for (const cue of cues) {
  const fn = synth[cue.kind];
  if (!fn) throw new Error(`unknown cue kind "${cue.kind}" at t=${cue.t}`);
  const fx = fn(cue);
  const pk = peakOf(fx.L, fx.R) || 1;
  const g = (scorePeak * dbToLin(LEVEL_DB[cue.kind] + (cue.gain ?? 0))) / pk;
  const i0 = Math.round(cue.t * SR);
  for (let j = 0; j < fx.L.length && i0 + j < N; j++) {
    const l = fx.L[j] * g, r = fx.R[j] * g;
    dryL[i0 + j] += l; dryR[i0 + j] += r;
    sendL[i0 + j] += l * SEND[cue.kind]; sendR[i0 + j] += r * SEND[cue.kind];
  }
}

const wet = reverb(sendL, sendR, { feedback: 0.86, damp: 0.35, pre: 0.012, hp: 300, lp: 9000 });
const L = new Float32Array(N), R = new Float32Array(N);
for (let i = 0; i < N; i++) { L[i] = score.L[i] + dryL[i] + wet[0][i]; R[i] = score.R[i] + dryR[i] + wet[1][i]; }
softLimiter(L, R, LIMIT_CEIL_DB);
filterBuf(L, "lp", 14000); filterBuf(R, "lp", 14000);
const fadeN = 2 * SR;
for (let i = N - fadeN; i < N; i++) { const g = 0.5 * (1 + Math.cos((Math.PI * (i - (N - fadeN))) / fadeN)); L[i] *= g; R[i] *= g; }
writeWav(path.join(outDir, 'audio.wav'), L, R, 5);
console.log('wrote', path.join(outDir, 'audio.wav'));
