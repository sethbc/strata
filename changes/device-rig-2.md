### Added
- The device rig checks the engine gate on a norns (#1391): its counts proven on a known burst and kept by command name, each set load and source-switch burst with the gate on, the raw loss at three window sizes, the repairs with the window opened, a step's lateness behind a seven-voice switch, and voices the check cannot see.
- The device rig measures each load's xruns and sclang's longest wait at 16, 60 and 300 s slots (#1388, #1404), its wait measure first shown seeing an injected stall.

### Fixed
- The device rig's load-steps probe follows the load since #1388's fix and fails loudly when a file it reads is missing (#1408).
- The engine gate's notes name the device rig's steps that set its run-time settings (#1411).
- The device rig no longer excuses a silent voice under the CM3 proxy with another run's figure (#1406).
- The device rig's reload check (3.4) needs buffers that held audio before, each back at its length (#1407).
- The device rig's set-load checks (17.2, 17.4) show the named set loaded, and 17.2 finds cuts in SETUP's list by its key (#1409).
- The device rig counts norns' own documented clock resume line apart from other errors after a reload (#1410).
- The device rig judges #1388 and #1404 over every run of a commit known to hold the fix, each xrun at a load named with the file that holds it, #1388 needing the CM3 proxy's figure; a judge given no evidence of its check reads NOT YET, never a pass or a crash.
- The device rig reads evidence older than a field a rule reads as a check not made (NOT YET, naming the step to rerun), never as a failure (17.2, 17.3, 17.4).
- The device rig's lateness step (#1391) puts back the tempo, the scene sequencer, each voice's source, pattern length, division and swing, every step's level and the patterns' transport it changes; a killed run's sclang ticker and hit receiver are removed at the next run's start, and a killed run's kept state is put back before the next lateness step keeps any.
- The device rig checks that each #1391 run recorded the gate's settings it was to run at, tells the hooks' cost, a set load's time against the window opened and that each checks-off figure is one trial, bounds #1410's resume lines by their measured rate, names each file a rejudge lacks, and reads the CM3 proxy's unread fields as NOT YET.
- The device rig's #1388 and #1404 pass only on 29 loads at each slot length, enough to rule out a failure at one load in ten at 95 %; fewer read NOT YET with the loads held and needed. #1391's row and its count proof say what their one trial rules out.
- The device rig's 3.4 needs each restored slot to hold more than 0 s, reads 17.3, 6.1, #1389 and 4.4 with fields missing as NOT YET, counts only norns' own clock module's resume line for #1384, and tells #1391's checks-off spread with the hooks on.
