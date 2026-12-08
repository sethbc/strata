### Fixed
- The engine check's mix area now edits a voice's dry level while it sounds before its stop and restart, so it fails if the stage's dry fade flag stops working (#2025). Its dry edit after the restart now comes four blocks after it in server time, so it also fails if the flag leaves the fade's lag time.
- `setReverb` ignores a call with a non-finite level, size, damping or delay to reverb, with one console line, on both tiers: a NaN size or damping no longer silences the reverb until a bypass, and a NaN level no longer reaches the output (#2028).
- The engine no longer keeps the memory folder's unused `budget` field, which nothing has read since #1827, and the files notes no longer describe it (#2022).
- Two engine comments say what the code does: the stage's dry baseline is set whenever the voice is silent, and a type switch restarts each extra note as the voice's kind of note (a ring stream under a hold freeze) (#2030).
- The lifecycle notes give the engine's start and free reply counts at one commit, with the 128 sliced Stretch tables (332 buffers each way) and the syncs, so the rows sum to the totals (#2029).
- The memory notes' buffer memory total on standard is about 92.6 MB, the sum of the slots, the rings, the input ring and the fixed sets the same sentence lists (#2023).
- The files notes' sweep rule names the onset pass's temporary float files beside a save's among what the stale sweep deletes (#2024).
- The lifecycle notes say how a ring grain synth leaves `ringReaders`: `forgetGrainReader`, called by both of its watchers when it frees, `voiceSynthFreed` for a voice's own grain synth and `watchNoteSynth` for an extra note's (#2074).
- The engine check's notes area asserts that the two never-started cutting synths the pool's cap leaves are forgotten at their judgment, where it waited and sent noteOffs that checked nothing (#2054).
