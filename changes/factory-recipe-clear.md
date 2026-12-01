### Fixed
- The factory build tool's `r.step` clears a step's notes when given an empty list, instead of refusing it, and `r.step(voice, step, 0, {clear = true})` clears everything a step held, so a chord a recipe gave a step for one scene no longer stays on it, silent, in the set's later scenes (#1328).
