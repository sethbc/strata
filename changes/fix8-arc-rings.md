### Changed
- The arc's notes for contributors describe the rings as the code draws them: first positions, SEQ's level ring, the pages with ALT rings and a button, and the fills' names (no behavior change) (#1954).
- The patterns grid page keeps its picked voice, lane values and LN arming through the pane engine's one path to a page's state, `S.lib.grid_pane.page_state`, which checks its port and page name, instead of a copy of its own (no behavior change) (#1950).

### Fixed
- An arc ring that steps through choices or numbers (VOICE's choice, number and type rows, the SEQ tempo ring, the LFO page's clocked rate, morph scene B on SCENES and on MOD with ALT, the slice editor's count, sensitivity and tempo rings) lights one LED at its first value instead of looking off, and keeps it at full brightness at every value above, with neighboring values told apart wherever the ring's LEDs can show them (#1952).
- VOICE's `type` ring follows the type being turned to while it waits to apply, drawn dim like its name, instead of jumping once the ring rests (#1953).
