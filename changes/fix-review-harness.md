### Fixed

- Off-device tests now reproduce MIDI map feedback for number and option parameters and the precision of norns poll values.
- The native engine check accepts relative norns paths and rejects logs with contradictory results.
- Both engine checks fail a log holding scsynth's `*** ERROR:` line, and resolve a relative norns checkout (and the Docker check a relative log folder) from the caller's directory when `CDPATH` is set.
- The command sync check counts grouped arguments and table constructors.
- Serial Lua test runs report an attempted early exit, run the remaining cases and clean up their temporary files.
