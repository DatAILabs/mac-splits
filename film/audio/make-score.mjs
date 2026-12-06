// Synthesises the 75 s score for the Splits film -> film/out/score.wav
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import {
  SR, N, BEAT, BAR, RESOLVE_T, mtof, clamp, smooth, rng, curve, Biquad, filterBuf, filterVar,
  reverb, softLimiter, writeWav, CHORDS, chordName, chordSegments, hitSound, sceneAt,
} from './lib.mjs';

// ------------------------------------------------------------ tuning
const MASTER_GAIN = 0.66;       // pre-limiter gain: sets integrated loudness
const LIMIT_CEIL_DB = -2.0;     // limiter ceiling (true peak target < -1 dBTP)
const DRIVE = 1.25;             // tape-style tanh drive
const LP_MASTER_HZ = 14000;
const PAD_DETUNE_CENTS = 9;
const PAD_VOICE = 0.07;
const SIDECHAIN_DEPTH = 0.3;
const MIX = { pad: 1.0, padWet: 0.55, pluck: 0.55, pluckWet: 0.4, mel: 0.28, melWet: 0.5, sub: 0.5, kick: 0.6, tick: 0.5, hat: 0.5, fx: 0.8, fxWet: 0.4 };

const SEED = 20260930;
const rnd = rng(SEED);
const jitter = (ms) => (rnd() * 2 - 1) * (ms / 1000);
const stereo = () => ({ l: new Float32Array(N), r: new Float32Array(N) });
const pan2 = (p) => { const a = ((clamp(p, -1, 1) + 1) * Math.PI) / 4; return [Math.cos(a), Math.sin(a)]; };

// ------------------------------------------------------- automation (t -> value)
const padGain = curve([[0, 0], [0.4, 0], [4.8, 0.32], [5, 0.6], [10, 0.6], [10.5, 0.5], [22.4, 0.5], [24, 1.0], [36.5, 1.0], [37.5, 0.7], [38.5, 0.2], [47, 0.2], [47.5, 0.3], [52.5, 0.5], [57.4, 1.0], [57.7, 1.0], [60, 0.85], [60.8, 0.3], [64.5, 0.3], [65.4, 0.35], [66.8, 0.75], [69, 0.6], [72, 0.25], [74, 0.08], [75, 0]]);
const padCut = curve([[0, 450], [5, 650], [5.2, 800], [10, 1000], [11, 2200], [22.4, 2200], [30, 5200], [36.5, 6000], [38.5, 1000], [47.5, 800], [52.5, 1200], [57.4, 3200], [57.7, 5500], [60, 4000], [60.8, 1200], [65, 1200], [67, 2600], [72, 1100], [75, 600]]);
const chorusAmt = curve([[0, 0.25], [22, 0.3], [24, 0.7], [37, 0.7], [39, 0.25], [57.4, 0.25], [58, 0.55], [60, 0.3]]);
const subGain = curve([[0, 0], [0.8, 0], [1.6, 0.5], [4.6, 0.5], [5, 0.3], [10, 0.3], [22.5, 0.4], [37.5, 0.35], [38.2, 0.2], [47.5, 0.2], [52.5, 0.3], [57.5, 0.5], [60, 0.4], [62, 0.12], [65, 0.3], [70, 0.25], [74, 0]]);
const pluckGain = curve([[9.9, 0.6], [22.4, 0.6], [24, 0.7], [37.5, 0.7], [38.5, 0.75], [47.4, 0.75], [57.4, 0.45]]);

// ------------------------------------------------------------- PAD
function renderPad() {
  const L = new Float32Array(N), R = new Float32Array(N);
  for (const { a, b, name } of chordSegments()) {
    const att = a === 0 ? 2.4 : 0.9, rel = 1.1;
    const i0 = Math.floor(a * SR), i1 = Math.min(N, Math.ceil((b + rel) * SR));
    const env = new Float32Array(i1 - i0);
    for (let i = i0; i < i1; i++) { const t = i / SR; env[i - i0] = smooth((t - a) / att) * smooth((b + rel - t) / rel); }
    CHORDS[name].pad.forEach((m, ni) => {
      [-1, 0, 1].forEach((dv) => {
        const f = mtof(m) * 2 ** ((dv * PAD_DETUNE_CENTS) / 1200);
        const [gl, gr] = pan2(dv * 0.75 + (ni % 2 ? 0.2 : -0.2));
        const dt = f / SR;
        let ph = rnd();
        for (let i = i0; i < i1; i++) {
          let v = 2 * ph - 1;
          if (ph < dt) { const t = ph / dt; v -= 2 * t - t * t - 1; }
          else if (ph > 1 - dt) { const t = (ph - 1) / dt; v -= t * t + 2 * t + 1; }
          ph += dt; if (ph >= 1) ph -= 1;
          const s = v * env[i - i0] * PAD_VOICE;
          L[i] += s * gl; R[i] += s * gr;
        }
      });
    });
  }
  for (const ch of [L, R]) { filterBuf(ch, 'hp', 110); filterVar(ch, 'lp', padCut, 0.6); filterVar(ch, 'lp', padCut, 0.9); }
  // stereo chorus (cross-fed modulated delays)
  const oL = new Float32Array(N), oR = new Float32Array(N);
  for (let i = 0; i < N; i++) {
    const t = i / SR, amt = chorusAmt(t);
    const dl = (0.014 + 0.004 * Math.sin(2 * Math.PI * 0.27 * t)) * SR;
    const dr = (0.014 + 0.004 * Math.sin(2 * Math.PI * 0.27 * t + 2.6)) * SR;
    const rd = (buf, d) => { const x = i - d, k = Math.floor(x), fr = x - k; return k < 0 ? 0 : buf[k] * (1 - fr) + buf[k + 1] * fr; };
    oL[i] = L[i] * 0.75 + amt * rd(R, dl);
    oR[i] = R[i] * 0.75 + amt * rd(L, dr);
  }
  for (let i = 0; i < N; i++) { const g = padGain(i / SR); oL[i] *= g; oR[i] *= g; }
  return { l: oL, r: oR };
}

// ------------------------------------------------------------- SUB + KICK
function renderSub(bus) {
  for (const { a, b, name } of chordSegments()) {
    const f = mtof(CHORDS[name].root), att = a === 0 ? 1.0 : 0.12, rel = 0.4;
    const i1 = Math.min(N, Math.ceil((b + rel) * SR));
    for (let i = Math.floor(a * SR); i < i1; i++) {
      const t = i / SR, ph = 2 * Math.PI * f * t;
      const s = (Math.sin(ph) + 0.22 * Math.sin(2 * ph)) * smooth((t - a) / att) * smooth((b + rel - t) / rel) * subGain(t) * MIX.sub;
      bus.l[i] += s; bus.r[i] += s;
    }
  }
}

function kickVelocity(t, k) {
  const sc = sceneAt(t + 1e-6);
  if (sc === 1) return t >= 6.2 ? 0.5 : 0;
  if (sc === 2) return 0.55;
  if (sc === 3) return 0.6;
  if (sc === 4) return k % 4 === 0 ? 0.3 : 0;
  if (sc === 5) return t >= RESOLVE_T - 1e-6 ? 0.6 : 0;
  if (sc === 6) return Math.abs(t - 60) < 1e-6 ? 0.45 : Math.abs(t - 61.25) < 1e-6 ? 0.28 : 0;
  return 0;
}

function renderKicks(bus, duck) {
  const len = Math.round(0.6 * SR);
  for (let k = 0; k * BEAT < N / SR; k++) {
    const t0 = k * BEAT, vel = kickVelocity(t0, k);
    if (!vel) continue;
    const i0 = Math.round(t0 * SR);
    let ph = 0;
    for (let j = 0; j < len && i0 + j < N; j++) {
      const t = j / SR;
      ph += (2 * Math.PI * (50 + 70 * Math.exp(-t / 0.03))) / SR;
      const s = Math.sin(ph) * (1 - Math.exp(-t / 0.003)) * Math.exp(-t / 0.17) * vel * MIX.kick;
      bus.l[i0 + j] += s; bus.r[i0 + j] += s;
    }
    const dlen = Math.round(0.5 * SR);
    for (let j = 0; j < dlen && i0 + j < N; j++) duck[i0 + j] = Math.max(duck[i0 + j], vel * Math.exp(-j / SR / 0.16));
  }
}

// ------------------------------------------------------------- TICK / HAT
function noiseHit(bus, t0, type, f, q, tau, level, pan) {
  const len = Math.round(tau * 7 * SR), i0 = Math.round(t0 * SR);
  const bq = new Biquad(type, f, q), [gl, gr] = pan2(pan);
  for (let j = 0; j < len && i0 + j < N; j++) {
    const s = bq.process(rnd() * 2 - 1) * Math.exp(-j / SR / tau) * level;
    bus.l[i0 + j] += s * gl; bus.r[i0 + j] += s * gr;
  }
}

function renderPerc(bus) {
  for (let k = 0; k * BEAT < 75; k++) {
    const t = k * BEAT + BEAT / 2, sc = sceneAt(t);
    const on = (sc === 1 && t >= 6.5) || sc === 2 || sc === 3 || (sc === 5 && t >= RESOLVE_T);
    if (on) noiseHit(bus, t, 'bp', 3200, 2.5, 0.018, MIX.tick * 1.6 * (sc === 3 ? 0.8 : 1), 0.25);
  }
  const step = BEAT / 4, acc = [0.4, 0.5, 0.8, 0.5];
  for (let k = 0; k * step < 75; k++) {
    const t = k * step, sc = sceneAt(t);
    const lvl = sc === 2 ? 1 : sc === 3 ? 0.55 : sc === 5 && t >= RESOLVE_T ? 0.5 : 0;
    if (lvl) noiseHit(bus, t + jitter(4), 'hp', 7000, 0.7, 0.022, MIX.hat * 0.5 * acc[k % 4] * lvl * (0.85 + 0.3 * rnd()), k % 2 ? 0.35 : -0.35);
  }
}

// ------------------------------------------------------------- PLUCKS
const PL_AMPS = [1, 0.35, 0.18, 0.1];
const PL_TAU = 0.34;
const ARP_PAT = [0, 2, 1, 3, 2, 4, 3, 1];
const ARP_VEL = [1, 0.55, 0.75, 0.55, 0.9, 0.55, 0.75, 0.6];

function pluck(bus, t0, midi, vel, pan) {
  const f0 = mtof(midi), i0 = Math.round(t0 * SR);
  [-1, 1].forEach((v) => {
    const f = f0 * 2 ** ((v * 6) / 1200), [gl, gr] = pan2(pan + v * 0.28);
    PL_AMPS.forEach((amp, ki) => {
      const k = ki + 1, tau = PL_TAU / k ** 0.55, len = Math.min(N - i0, Math.round(tau * 7 * SR));
      const w = (2 * Math.PI * f * k) / SR, cw = Math.cos(w), sw = Math.sin(w), a = amp * vel ** k * 0.5;
      let s = 0, c = 1;
      const dec = Math.exp(-1 / SR / tau);
      let e = 1;
      for (let j = 0; j < len; j++) {
        const o = s * a * e * (1 - Math.exp(-j / SR / 0.0015));
        bus.l[i0 + j] += o * gl; bus.r[i0 + j] += o * gr;
        const ns = s * cw + c * sw; c = c * cw - s * sw; s = ns; e *= dec;
      }
    });
  });
}

function renderPlucks(bus) {
  const step = BEAT / 2;
  for (let k = 0; k * step < 75; k++) {
    const t = k * step;
    if (!((t >= 10 && t < 47.5) || (t >= RESOLVE_T && t < 60))) continue;
    const ch = CHORDS[chordName(t)], idx = ARP_PAT[k % 8], g = pluckGain(t);
    const vel = clamp(ARP_VEL[k % 8] * (0.9 + 0.2 * rnd()) * g, 0, 1);
    const tt = t + jitter(6), pan = (idx / 4 - 0.5) * 1.1;
    pluck(bus, tt, ch.arp[idx], vel, pan);
    if (t >= 22.5 && t < 37.5) pluck(bus, tt + jitter(2), ch.arp[idx] + 12, vel * 0.5, -pan);
  }
  // S7 single motif, then the first tone of the resolution
  [[62.8125, 72, 0.7], [63.4375, 74, 0.6], [64.0625, 77, 0.65], [65.0, 81, 0.5]].forEach(([t, m, v]) => pluck(bus, t, m, v, 0.1));
}

// ------------------------------------------------------------- MELODY
function renderMelody(bus) {
  const notes = [69, 72, 76, 77, 81, 79];
  notes.forEach((m, i) => {
    const a = 22.5 + i * BAR + jitter(8) + 0.02, rel = 1.4, att = 0.18;
    const i0 = Math.round(a * SR), i1 = Math.min(N, Math.round((a + BAR + rel) * SR));
    [-1, 1].forEach((v) => {
      const f = mtof(m) * 2 ** ((v * 5) / 1200), [gl, gr] = pan2(v * 0.35);
      let ph = 0;
      for (let j = i0; j < i1; j++) {
        const t = j / SR - a;
        const vib = 1 + 0.002 * smooth((t - 0.5) / 1) * Math.sin(2 * Math.PI * 5 * t);
        ph += (2 * Math.PI * f * vib) / SR;
        const env = smooth(t / att) * smooth((a + BAR + rel - j / SR) / rel);
        const s = (Math.sin(ph) + 0.3 * Math.sin(2 * ph) + 0.12 * Math.sin(3 * ph)) * env * 0.5 * MIX.mel;
        bus.l[j] += s * gl; bus.r[j] += s * gr;
      }
    });
  });
}

// ------------------------------------------------------------- RISERS / HITS
function riser(bus, t0, t1, f0, f1, level, noiseLevel = 0.35) {
  const i0 = Math.round(t0 * SR), i1 = Math.round(t1 * SR), len = i1 - i0;
  const bpL = new Biquad('bp', 300, 1.4), bpR = new Biquad('bp', 300, 1.4);
  let ph1 = 0, ph2 = 0;
  for (let j = 0; j < len; j++) {
    const p = j / len, g = p ** 2.2 * Math.min(1, (len - j) / (0.02 * SR));
    if (j % 48 === 0) { const fc = 250 * (8000 / 250) ** p; bpL.set('bp', fc, 1.4); bpR.set('bp', fc, 1.4); }
    const f = f0 * (f1 / f0) ** p;
    ph1 += (2 * Math.PI * f * 0.997) / SR; ph2 += (2 * Math.PI * f * 1.003) / SR;
    bus.l[i0 + j] += (bpL.process(rnd() * 2 - 1) * noiseLevel + Math.sin(ph1) * level) * g;
    bus.r[i0 + j] += (bpR.process(rnd() * 2 - 1) * noiseLevel + Math.sin(ph2) * level) * g;
  }
}

function addHit(bus, t0, rootMidi, level) {
  const h = hitSound(rootMidi - 12, rnd), i0 = Math.round(t0 * SR);
  for (let j = 0; j < h.L.length && i0 + j < N; j++) { bus.l[i0 + j] += h.L[j] * level; bus.r[i0 + j] += h.R[j] * level; }
}

// ============================================================= BUILD
console.log('rendering...');
const pad = renderPad();
const dry = stereo(), plk = stereo(), mel = stereo(), fx = stereo();
const duck = new Float32Array(N);

renderSub(dry);
renderKicks(dry, duck);
renderPerc(dry);
renderPlucks(plk);
renderMelody(mel);
riser(fx, 3.0, 5.0, 146.83, 587.33, 0.1);
riser(fx, 35.0, 37.5, 146.83, 587.33, 0.1);
riser(fx, 52.5, 57.5, 130.81, 523.25, 0.07, 0.3);
addHit(fx, 5.0, CHORDS[chordName(5.0)].root, 0.35);
addHit(fx, 65.0, CHORDS[chordName(65.0)].root, 0.35);

// sidechain: duck the pad on kicks (3 ms smoothing)
let sm = 0;
for (let i = 0; i < N; i++) {
  sm += (duck[i] - sm) * (duck[i] > sm ? 0.007 : 0.0005);
  const g = 1 - SIDECHAIN_DEPTH * Math.min(1, sm * 1.6);
  pad.l[i] *= g; pad.r[i] *= g;
}

console.log('reverb...');
const sumBus = (parts) => {
  const l = new Float32Array(N), r = new Float32Array(N);
  for (const [b, g] of parts) for (let i = 0; i < N; i++) { l[i] += b.l[i] * g; r[i] += b.r[i] * g; }
  return [l, r];
};
const [longL, longR] = sumBus([[pad, 0.5], [mel, MIX.melWet], [fx, MIX.fxWet]]);
const longWet = reverb(longL, longR, { feedback: 0.93, damp: 0.35, pre: 0.025, hp: 180, lp: 8000 });
const [shortL, shortR] = sumBus([[plk, MIX.pluckWet]]);
const shortWet = reverb(shortL, shortR, { feedback: 0.88, damp: 0.3, pre: 0.012, hp: 250, lp: 9000 });

const outL = new Float32Array(N), outR = new Float32Array(N);
for (let i = 0; i < N; i++) {
  outL[i] = pad.l[i] * MIX.pad + plk.l[i] * MIX.pluck + mel.l[i] + dry.l[i] + fx.l[i] * MIX.fx + longWet[0][i] * MIX.padWet + shortWet[0][i];
  outR[i] = pad.r[i] * MIX.pad + plk.r[i] * MIX.pluck + mel.r[i] + dry.r[i] + fx.r[i] * MIX.fx + longWet[1][i] * MIX.padWet + shortWet[1][i];
}

// master: 30 Hz high-pass, tape tanh, limiter, 14 kHz low-pass, fades
for (const ch of [outL, outR]) {
  filterBuf(ch, 'hp', 30);
  for (let i = 0; i < N; i++) ch[i] = Math.tanh(ch[i] * MASTER_GAIN * DRIVE) / DRIVE;
}
softLimiter(outL, outR, LIMIT_CEIL_DB);
for (const ch of [outL, outR]) filterBuf(ch, 'lp', LP_MASTER_HZ);
const fadeN = 2 * SR, inN = Math.round(0.02 * SR);
for (let i = 0; i < N; i++) {
  let g = 1;
  if (i >= N - fadeN) g = 0.5 * (1 + Math.cos((Math.PI * (i - (N - fadeN))) / fadeN));
  if (i < inN) g *= 0.5 * (1 - Math.cos((Math.PI * i) / inN));
  outL[i] *= g; outR[i] *= g;
}

const outDir = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..', 'out');
fs.mkdirSync(outDir, { recursive: true });
writeWav(path.join(outDir, 'score.wav'), outL, outR);
console.log('wrote', path.join(outDir, 'score.wav'));
