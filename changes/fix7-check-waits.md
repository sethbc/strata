### Fixed
- The engine check's buffer reads no longer wait for ever on a lost server reply: they go through a bounded helper, and a structure test refuses `Buffer.loadToFloatArray` and the other syncing class-library calls in the check (#1855).
- The engine check's boot no longer waits for its deadline when a server reply is lost at boot: it fails 15 s after scsynth first answers, with a line naming the boot (#1865).
