### Fixed
- Device rig: with no set-aside window open, every step that needs one refuses saying what it writes or replaces on the device (`step tier` and `step proof6`: Strata's `performance.data`), where all gave the set loads' and slot writes' reason; the notes' session order runs `step proof6` after `step first_run` opens the window, and the Steps table marks every step that needs the window (#2120).
- Device rig: `step tier` (with or without arguments) and `step proof6` finding a `tier-original.json` kept before #2049 name the file and give its by-hand line at once, writing nothing to the device: with no window open in their refusal, and with one open before `step proof6` runs its benchmark and CPU windows (#2121).

### Changed
- Device rig notes: the put-back's window check names the calls `norns.put_back_files` makes (`open_window_identity` and `same_window`, as `kept_here` does); it changes no behavior (#2139).
