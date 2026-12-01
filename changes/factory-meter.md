### Added
- The scene meter, a drafting aid for the factory sets: `lua tools/factory/lib/meter.lua <factory dir> <key> [--tier high|standard] [--seconds 20]` plays each scene of a built set into the real engine on a silent server and prints its peak, RMS, left and right RMS, eight octave bands and whether the master's limiter worked.
- The engine check's launcher runs the script `STRATA_ENGINE_CHECK_SCRIPT` names when it is set (the meter's), `test/engine_check.scd` otherwise.
