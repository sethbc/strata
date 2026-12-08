### Changed
- The factory tool's tests now fail if a build stops clearing a hidden folder an earlier failed build left in `--out`, which would otherwise install the stale set (no behavior change: the tool already cleared it) (#1907).
- The factory tool's tests now cover its LuaJIT refusal, its removal of a half-written set and of its staging folder, its refusal of a failed write and of an existing set folder, and a session's refusals (no behavior change) (#1908).

### Fixed
- The factory tool's `r.set` refuses a value outside a param's range however small the overshoot, where a value past it by less than one step was clipped silently (#1904).
- The factory tool's `r.set` refuses a fraction for a whole-number param, and its rules fail a `set.params` line holding one, which the loader would round (#1906).
- The factory tool's `verify` no longer blames `set.params` a second time for a line the load skipped, such as one whose audio file is missing, and names a line holding no number as such rather than as out of range (#1905).
- The factory tool's `pack` no longer falls back to a retired set recipe: a key `--out`'s index does not list is refused with how to name the set there, and the recipes test now builds only the tool's fixture recipe, with no test that could not fail (#1902).
