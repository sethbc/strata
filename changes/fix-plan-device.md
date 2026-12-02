### Added
- The device helper's `take-saves <new dir>` copies the save measurement's WAVs (which now land in `dust/audio/strata/save-latency/`) to the workstation and removes exactly those from the device, by name (#1363).

### Fixed
- The device helper's `restore` of an earlier day's kept folder runs in two steps: `restore --kept <date>` lists the data folder and prints a value, and `restore --kept <date> --confirm <value>` copies the data folder to the workstation, checks the copy and only then removes it; `--yes` no longer deletes (#1359).
- The device helper waits for the engine to be freed and its writes to land before `set-aside` moves the data folder, says what to remove by hand when `restore` refuses a session's leftovers, reports a restore done when only the rename's reply was lost, pushes no hidden draft folder, and pulls a PSET from a device without `samples.data` or `buffers.data`; its REPL client waits for a whole answer line, and the preset reload measurement takes the kept folder's name `set-aside` prints and refuses any other (#1363).
