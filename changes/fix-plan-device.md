### Fixed
- The device helper's `restore` of an earlier day's kept folder runs in two steps: `restore --kept <date>` lists the data folder and prints a value, and `restore --kept <date> --confirm <value>` copies the data folder to the workstation, checks the copy and only then removes it; `--yes` no longer deletes (#1359).
