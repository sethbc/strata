### Fixed
- An `io.data` that cannot be read at start and cannot be moved aside (every backup name taken) is no longer written over at the end of the session or by a rig setting you change: the change holds for the session only, and the console says once that it is not saved (#1945).
- A `grids.data` that cannot be read at start and cannot be moved aside is no longer written over by the next grid rotation on SETUP: the rotation holds for the session only, and the console says once that it is not saved (#2000).
- A `notes.data` that cannot be read at start and cannot be moved aside is no longer written over by the next note pool change on SETUP: the pool holds for the session only, and the console says once that it is not saved (#2001).
- After a start that stopped before the rig settings or grid rotations were read, a rig setting or rotation you change no longer writes the defaults over the saved `io.data` or `grids.data`: the change holds for the session only (#2011).
