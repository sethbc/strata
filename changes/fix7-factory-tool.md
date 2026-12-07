### Fixed
- The factory tool's tests now fail if a build stops clearing a hidden folder an earlier failed build left in `--out`, which would otherwise install the stale set (#1907).
- The factory tool's tests now cover its LuaJIT refusal, its removal of a half-written set and of its staging folder, its refusal of a failed write and of an existing set folder, and a session's refusals (#1908).
- The factory tool's `r.set` refuses a value outside a param's range however small the overshoot, where a value past it by less than one step was clipped silently (#1904).
- The factory tool's `r.set` refuses a fraction for a whole-number param, and its rules fail a `set.params` line holding one, which the loader would round (#1906).
- The factory tool's `verify` no longer blames `set.params` a second time for a line the load skipped, such as one whose audio file is missing, and names a line holding no number as such rather than as out of range (#1905).
