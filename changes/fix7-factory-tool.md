### Fixed
- The factory tool's tests now fail if a build stops clearing a hidden folder an earlier failed build left in `--out`, which would otherwise install the stale set (#1907).
