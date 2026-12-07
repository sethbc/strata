### Changed

- The engine's `prepareStretch` clips an out-of-range grain size or density, and ignores with a console line a frame count, voice or marker list it cannot use, keeping the voice's preparation.

### Fixed

- Sliced Stretch corrects the pitch at any pan wander, the default 50 % included.
- A sliced Stretch voice that a running scatter no longer moves (locked, or scatter on cutoff or amp alone) is corrected again once scatter's glide has settled.
- Sliced Stretch keeps a phase table for every slice of a 64-slice slot, and of two voices on two such slots, so notes stay corrected after the first pass.
