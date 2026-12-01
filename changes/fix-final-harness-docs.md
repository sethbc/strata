### Fixed

- The Docker engine check's `-c` without `-n` classifies every run in the log folder, not only the first.
- The native engine check runs, and removes its work folder, when `TMPDIR` is a relative path.
- The gesture recorders' invariant reads a metro's `is_running` alone, as norns and the test stubs both set it.
