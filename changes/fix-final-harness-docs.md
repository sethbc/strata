### Fixed

- The Docker engine check's `-c` without `-n` classifies every run in the log folder, not only the first.
- The native engine check runs, and removes its work folder, when `TMPDIR` is a relative path.
