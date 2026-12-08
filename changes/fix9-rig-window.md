### Fixed
- Device rig: `step tier` and `step proof6` with no set-aside window open refuse saying they write Strata's `performance.data`, not that they load a set or replace a slot; the notes' session order runs `step proof6` after `step first_run` opens the window, and the Steps table marks every step that needs the window (#2120).
- Device rig: with no set-aside window open, `step tier` (with or without arguments) and `step proof6` finding a `tier-original.json` kept before #2049 name the file and give its by-hand line in their refusal, writing nothing to the device (#2121).
