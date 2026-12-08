### Fixed
- Device rig: `step tier` and `step proof6` with no set-aside window open refuse saying they write Strata's `performance.data`, not that they load a set or replace a slot; the notes' session order runs `step proof6` after `step first_run` opens the window, and the Steps table marks every step that needs the window (#2120).
