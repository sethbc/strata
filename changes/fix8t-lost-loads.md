### Fixed
- After two quick loads into one buffer slot with one of them lost on the way to the engine, a refused reload no longer shows (and saves in buffers.data) the older file the engine may not hold: the slot shows that what it holds is not known (no file named, `wait`) until the next load, clear or recording (#2064).
- A buffer load and the recording sent right after it both lost on the way to the engine, then a refused reload, no longer leave the slot nameless and drop its file from buffers.data: the slot shows, and keeps, the file the engine still plays (#2041).
