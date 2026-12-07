### Fixed
- The engine check's failed-start switch check now makes its three source switches before the start's own judgment, so it covers the switch rows it names (#1807).
- The engine check's reply-flood check frees an engine holding the most a played session can (the full note pool, every LFO, scatter, every envelope route, a recording in every slot, a fading set on every voice), with free's ceiling set from the device socket's capacity, and the lifecycle notes give the measured counts (#1815).
- The command check's per-slot record of a recording's named load (`recordedAfterLoad`) is documented, and the engine checks that drive `checkCommands` put it back as they found it (#1809).
- The engine notes name sliced Stretch's reads (`stretchReadBatch`) beside `ringHeadFrame` as the waits on a `Condition` of their own that post no line at a give-up (#1808).
- The engine notes and AGENTS.md say when `lib/Engine_Strata.sc` may change (a class variable for state that outlives an instance, and the generic `alloc` and `free`) and what its class variables hold (#1813).
- The structure notes list all twelve voice-type defs and name the CI shard `modulation,freeze,envelopes,tuning,reverb` as the workflow spells it (#1816).
