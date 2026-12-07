### Fixed
- The engine check's buffer reads no longer wait for ever on a lost server reply: they go through a bounded helper, and a structure test refuses `Buffer.loadToFloatArray` and the other syncing class-library calls in the check (#1855).
