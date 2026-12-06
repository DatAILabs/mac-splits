Run `node film/audio/make-score.mjs` to write `film/out/score.wav` (75 s, 48 kHz stereo, 16-bit, deterministic seed).
Then run `node film/audio/make-sfx.mjs` to mix cues over it into `film/out/audio.wav`; it reads `film/cues.json`, else `film/audio/cues.example.json`.
Cue format: `{"cues":[{"t":12.4,"kind":"snap"}]}`; kinds are tick, snap, whoosh (opt. `dir`, `dur`), tab (opt. `step` 0..5), rise (opt. `dur`), hit, chime; optional `gain` in dB.
Score constants in make-score.mjs: `MASTER_GAIN` (loudness, now 0.66 for about -16 LUFS), `LIMIT_CEIL_DB`, `DRIVE`, `SIDECHAIN_DEPTH`, `MIX`, and the automation curves `padGain`, `padCut`, `subGain`.
SFX constants in make-sfx.mjs: `LEVEL_DB` (peak dB under the score peak per kind), `SEND` (reverb send), `TAB_STEPS`; check with `ffmpeg -i film/out/audio.wav -af ebur128=peak=true -f null -`.
