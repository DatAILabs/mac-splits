// Shared DSP, WAV I/O and musical structure for the Splits film audio.
import fs from 'node:fs';

export const SR = 48000;
export const DUR = 75;
export const N = SR * DUR;
export const BPM = 96;
export const BEAT = 60 / BPM; // 0.625 s
export const BAR = 4 * BEAT; // 2.5 s

/** Scene boundaries in seconds: S1..S8. */
export const SCENES = [[0, 5], [5, 10], [10, 22.5], [22.5, 37.5], [37.5, 47.5], [47.5, 60], [60, 65], [65, 75]];
export const RESOLVE_T = 57.5;

export const mtof = (m) => 440 * 2 ** ((m - 69) / 12);
export const clamp = (x, a, b) => Math.min(b, Math.max(a, x));
export const dbToLin = (db) => 10 ** (db / 20);
export const smooth = (x) => { x = clamp(x, 0, 1); return x * x * (3 - 2 * x); };

export function rng(seed) {
  let a = seed >>> 0;
  return () => {
    a = (a + 0x6d2b79f5) >>> 0;
    let t = a;
    t = Math.imul(t ^ (t >>> 15), t | 1);
    t ^= t + Math.imul(t ^ (t >>> 7), t | 61);
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

/** Smoothstep-interpolated automation curve through [t, value] points. */
export function curve(pts) {
  return (t) => {
    if (t <= pts[0][0]) return pts[0][1];
    for (let i = 1; i < pts.length; i++) {
      if (t < pts[i][0]) {
        const [t0, v0] = pts[i - 1];
        const [t1, v1] = pts[i];
        return v0 + (v1 - v0) * smooth((t - t0) / (t1 - t0));
      }
    }
    return pts[pts.length - 1][1];
  };
}

// ---------------------------------------------------------------- filters
export class Biquad {
  constructor(type, f, q = 0.7071) { this.z1 = 0; this.z2 = 0; this.set(type, f, q); }
  set(type, f, q = 0.7071) {
    const w = (2 * Math.PI * Math.min(f, SR * 0.45)) / SR;
    const c = Math.cos(w), s = Math.sin(w), a = s / (2 * q);
    let b0, b1, b2;
    if (type === 'lp') { b0 = (1 - c) / 2; b1 = 1 - c; b2 = b0; }
    else if (type === 'hp') { b0 = (1 + c) / 2; b1 = -(1 + c); b2 = b0; }
    else { b0 = a; b1 = 0; b2 = -a; } // bp, constant 0 dB peak
    const a0 = 1 + a;
    this.b0 = b0 / a0; this.b1 = b1 / a0; this.b2 = b2 / a0;
    this.a1 = (-2 * c) / a0; this.a2 = (1 - a) / a0;
  }
  process(x) {
    const y = this.b0 * x + this.z1;
    this.z1 = this.b1 * x - this.a1 * y + this.z2;
    this.z2 = this.b2 * x - this.a2 * y;
    return y;
  }
}

export function filterBuf(buf, type, f, q = 0.7071) {
  const bq = new Biquad(type, f, q);
  for (let i = 0; i < buf.length; i++) buf[i] = bq.process(buf[i]);
  return buf;
}

/** Filter with cutoff automation fn(t seconds); coefficients refreshed every `step` samples. */
export function filterVar(buf, type, fn, q = 0.7071, step = 64, t0 = 0) {
  const bq = new Biquad(type, fn(t0), q);
  for (let i = 0; i < buf.length; i++) {
    if (i % step === 0) bq.set(type, fn(t0 + i / SR), q);
    buf[i] = bq.process(buf[i]);
  }
  return buf;
}

// ----------------------------------------------------------------- reverb
const COMB = [1116, 1188, 1277, 1356, 1422, 1491, 1557, 1617].map((x) => Math.round((x * SR) / 44100));
const ALLPASS = [556, 441, 341, 225].map((x) => Math.round((x * SR) / 44100));

/** Freeverb-style stereo reverb (8 damped combs + 4 allpasses per channel). Returns wet only. */
export function reverb(inL, inR, { feedback = 0.9, damp = 0.3, pre = 0.02, spread = 23, hp = 200, lp = 9000 } = {}) {
  const n = inL.length;
  const preS = Math.round(pre * SR);
  const outs = [new Float32Array(n), new Float32Array(n)];
  for (let c = 0; c < 2; c++) {
    const sp = c ? Math.round((spread * SR) / 44100) : 0;
    const combs = COMB.map((d) => ({ b: new Float32Array(d + sp), i: 0, f: 0 }));
    const aps = ALLPASS.map((d) => ({ b: new Float32Array(d + sp), i: 0 }));
    const out = outs[c];
    for (let i = 0; i < n; i++) {
      const j = i - preS;
      const x = j >= 0 ? (inL[j] + inR[j]) * 0.015 : 0;
      let s = 0;
      for (let k = 0; k < combs.length; k++) {
        const cb = combs[k];
        const o = cb.b[cb.i];
        cb.f = o * (1 - damp) + cb.f * damp;
        cb.b[cb.i] = x + cb.f * feedback;
        if (++cb.i >= cb.b.length) cb.i = 0;
        s += o;
      }
      for (let k = 0; k < aps.length; k++) {
        const ap = aps[k];
        const bo = ap.b[ap.i];
        const o = -s + bo;
        ap.b[ap.i] = s + bo * 0.5;
        if (++ap.i >= ap.b.length) ap.i = 0;
        s = o;
      }
      out[i] = s * 3;
    }
    filterBuf(out, 'hp', hp, 0.7071);
    filterBuf(out, 'lp', lp, 0.7071);
  }
  return outs;
}

// ---------------------------------------------------------------- limiter
/** Lookahead peak limiter (linked stereo): gain never exceeds what keeps the sample under ceilDb. */
export function softLimiter(L, R, ceilDb = -2, lookMs = 5, releaseMs = 150) {
  const n = L.length, ceil = dbToLin(ceilDb);
  const g = new Float32Array(n);
  for (let i = 0; i < n; i++) {
    const m = Math.max(Math.abs(L[i]), Math.abs(R[i]));
    g[i] = m > ceil ? ceil / m : 1;
  }
  const W = (lookMs * SR) / 1000, Rl = (releaseMs * SR) / 1000;
  for (let i = n - 2; i >= 0; i--) g[i] = Math.min(g[i], g[i + 1] + 1 / W);
  let prev = 1;
  for (let i = 0; i < n; i++) { prev = Math.min(g[i], prev + 1 / Rl); L[i] *= prev; R[i] *= prev; }
}

export function peakOf(L, R) {
  let p = 0;
  for (let i = 0; i < L.length; i++) p = Math.max(p, Math.abs(L[i]), Math.abs(R[i]));
  return p;
}

// -------------------------------------------------------------------- WAV
export function writeWav(file, L, R, seed = 99) {
  const n = L.length, rnd = rng(seed);
  const buf = Buffer.alloc(44 + n * 4);
  buf.write('RIFF', 0); buf.writeUInt32LE(36 + n * 4, 4); buf.write('WAVE', 8);
  buf.write('fmt ', 12); buf.writeUInt32LE(16, 16); buf.writeUInt16LE(1, 20); buf.writeUInt16LE(2, 22);
  buf.writeUInt32LE(SR, 24); buf.writeUInt32LE(SR * 4, 28); buf.writeUInt16LE(4, 32); buf.writeUInt16LE(16, 34);
  buf.write('data', 36); buf.writeUInt32LE(n * 4, 40);
  const q = (x) => clamp(Math.round(x * 32767 + (rnd() - rnd())), -32768, 32767); // TPDF dither
  for (let i = 0; i < n; i++) {
    buf.writeInt16LE(q(L[i]), 44 + i * 4);
    buf.writeInt16LE(q(R[i]), 46 + i * 4);
  }
  fs.writeFileSync(file, buf);
}

export function readWav(file) {
  const b = fs.readFileSync(file);
  let p = 12, fmt = null, data = null;
  while (p + 8 <= b.length) {
    const id = b.toString('ascii', p, p + 4), size = b.readUInt32LE(p + 4);
    if (id === 'fmt ') fmt = { ch: b.readUInt16LE(p + 10), sr: b.readUInt32LE(p + 12), bits: b.readUInt16LE(p + 22) };
    if (id === 'data') data = b.subarray(p + 8, p + 8 + size);
    p += 8 + size + (size & 1);
  }
  if (!fmt || !data || fmt.bits !== 16 || fmt.ch !== 2 || fmt.sr !== SR) throw new Error(`${file}: expected 48 kHz stereo 16-bit PCM`);
  const n = data.length / 4;
  const L = new Float32Array(n), R = new Float32Array(n);
  for (let i = 0; i < n; i++) { L[i] = data.readInt16LE(i * 4) / 32768; R[i] = data.readInt16LE(i * 4 + 2) / 32768; }
  return { L, R };
}

// ------------------------------------------------------------- harmony
export const CHORDS = {
  Dm9: { root: 38, pad: [50, 57, 60, 64, 65], arp: [62, 65, 69, 72, 76] },
  Bbmaj7: { root: 34, pad: [53, 58, 62, 65, 69], arp: [62, 65, 69, 70, 74] },
  Fmaj7: { root: 41, pad: [53, 57, 60, 64, 67], arp: [65, 69, 72, 76, 79] }, // Fmaj7(add9)
  Csus4: { root: 36, pad: [48, 53, 55, 60, 65], arp: [60, 65, 67, 72, 77] },
  C: { root: 36, pad: [48, 55, 60, 64, 67], arp: [60, 64, 67, 72, 76] },
  Csus: { root: 36, pad: [48, 53, 55, 60, 62, 65], arp: [60, 65, 67, 72, 74] }, // held C sus2/4 for S6
};
const SEQ = {
  1: ['Dm9', 'Bbmaj7'],
  2: ['Dm9', 'Bbmaj7', 'Fmaj7', 'Csus4', 'Bbmaj7'],
  3: ['Dm9', 'Bbmaj7', 'Fmaj7', 'Csus4', 'Bbmaj7', 'Csus4'],
  4: ['Dm9', 'Bbmaj7', 'Fmaj7', 'Csus4'],
  6: ['Dm9', 'Bbmaj7'],
};

export function sceneAt(t) { return SCENES.findIndex(([a, b]) => t >= a && t < b); }

/** Chord name at time t. Csus4 bars resolve to C in their second half. */
export function chordName(t) {
  t += 1e-6;
  const sc = sceneAt(t);
  if (sc <= 0) return 'Dm9';
  if (sc === 5) return t < RESOLVE_T ? 'Csus' : 'Fmaj7';
  if (sc === 7) return 'Fmaj7';
  const x = (t - SCENES[sc][0]) / BAR;
  const bar = Math.floor(x);
  const name = SEQ[sc][Math.min(bar, SEQ[sc].length - 1)];
  return name === 'Csus4' && x - bar >= 0.5 ? 'C' : name;
}
export const chordRoot = (t) => CHORDS[chordName(t)].root;

/** Chord segments at half-bar resolution, merged where unchanged. */
export function chordSegments() {
  const segs = [];
  for (let k = 0; k < DUR / (BAR / 2); k++) {
    const a = k * (BAR / 2), name = chordName(a);
    if (segs.length && segs[segs.length - 1].name === name) segs[segs.length - 1].b = a + BAR / 2;
    else segs.push({ a, b: a + BAR / 2, name });
  }
  return segs;
}

// --------------------------------------------------------------- sounds
/** Soft low impact with a long tail. Returns { L, R } (about 4.5 s). */
export function hitSound(rootMidi, rnd) {
  const len = Math.round(4.5 * SR), fb = mtof(rootMidi);
  const L = new Float32Array(len), R = new Float32Array(len);
  const nl = new Float32Array(len), nr = new Float32Array(len);
  for (let i = 0; i < len; i++) { nl[i] = rnd() * 2 - 1; nr[i] = rnd() * 2 - 1; }
  filterBuf(nl, 'lp', 380, 0.8); filterBuf(nr, 'lp', 380, 0.8);
  let ph = 0;
  for (let i = 0; i < len; i++) {
    const t = i / SR;
    ph += (2 * Math.PI * fb * (1 + 1.2 * Math.exp(-t / 0.06))) / SR;
    const att = 1 - Math.exp(-t / 0.005);
    const tone = att * (Math.exp(-t / 1.0) * Math.sin(ph) + 0.35 * Math.exp(-t / 0.5) * Math.sin(2 * ph) + 0.12 * Math.exp(-t / 0.25) * Math.sin(4 * ph));
    const nz = att * Math.exp(-t / 0.4) * 1.6;
    L[i] = tone + nz * nl[i];
    R[i] = tone + nz * nr[i];
  }
  return { L, R };
}
