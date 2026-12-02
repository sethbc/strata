### Added
- The device rig checks the engine gate on a norns (#1391): its counts proven on a known burst and kept by command name, each set load and source-switch burst with the gate on, the raw loss at three window sizes, the repairs with the window opened, a step's lateness behind a seven-voice switch, and voices the check cannot see.
- The device rig measures each load's xruns and sclang's longest wait at 16, 60 and 300 s slots (#1388, #1404), its wait measure first shown seeing an injected stall.

### Fixed
- The device rig's load-steps probe follows the load since #1388's fix and fails loudly when a file it reads is missing (#1408).
- The engine gate's notes name the device rig's steps that set its run-time settings (#1411).
