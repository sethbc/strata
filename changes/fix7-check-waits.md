### Fixed
- The engine check's buffer reads no longer wait for ever on a lost server reply: they go through a bounded helper, and a structure test refuses `Buffer.loadToFloatArray` and the other syncing class-library calls in the check (#1855).
- The engine check's boot no longer waits for its deadline when a server reply is lost at boot: it fails 15 s after scsynth first answers, with a line naming the boot (#1865).
- The engine check runner's notes give every helper that waits on the server a row in their table of waits, and a docs test reads those helpers from the runner itself (#1857).
- The engine check's docs no longer name a helper that is gone, and give a full local run as about 39 minutes of areas, the workflow's sum, which a docs test now holds them to (#1860).
