### Changed
- The engine's `prepareStretch` clips an out-of-range grain size or density, and ignores with a console line a frame count, voice or marker list it cannot use, keeping the voice's preparation.
- The engine check plays the sliced Stretch detaches (note expression, source switch, recording, syncScan) and the one-shot level with a bound table, whatever an earlier check left on the voices (a test change, no behavior change).

### Fixed
- Sliced Stretch corrects the pitch at any pan wander, the default 50 % included.
- A sliced Stretch voice that a running scatter no longer moves (locked, or scatter on cutoff or amp alone) is corrected again once scatter's glide has settled.
- Sliced Stretch keeps a phase table for every slice of a 64-slice slot, and of two voices on two such slots, so notes stay corrected after the first pass.
