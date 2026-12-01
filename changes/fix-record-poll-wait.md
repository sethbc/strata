### Fixed
- The engine check's record test of the periodic buffer state waits for the new length's announcement, bounded, instead of a fixed 0.1 s, which a slow peaks mover could outlast (#1330).
