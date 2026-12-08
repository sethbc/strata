### Changed
- The engine check's rings area now fails when a ring writer ignores its phase bus and starts at frame 0; its old window let such a writer pass (a test change, no behavior change) (#1991).
- The engine check's performance area now holds the engine to refusing `buffer_seconds 60.0`, `6e1` and `0x3C` in the active file, the forms a number reader takes as 60 and Lua's reader refuses (a test change, no behavior change) (#1975).
- The engine check's onsets backstop is a twentieth of a 300 s pass's chunks (about 43), twice the most a message waited under load, so it now fails a pass that holds messages 44 to 87 chunks (a test change, no behavior change) (#2009).
- The tuning notes say the tuning table is one of the buffers `fixedBufferBytes` counts, as it has been since #1841 (no behavior change) (#1979).
- The variation notes no longer give stale sizes for the grain synths; they point to the memory notes, which keep the measured sizes and the room left (no behavior change) (#1980).
- The rings notes say who removes a `ringReaders` entry: `forgetGrainReader`, from a voice's grain synth's watcher and from an extra note's (no behavior change) (#1992).
- The output rings and freeze notes say a copy waits through the bounded `strataSync`, and that the start's check may start a missing output-ring writer again (no behavior change) (#1993).

### Fixed
- The Wave voice no longer aliases at high pitches: above about 240 Hz its brightest tables soften with the pitch, so no harmonic it plays folds back into the audible band, and a pitch bent past what the voice can play cleanly is silent; below that pitch it sounds exactly as before (#1978).
