### Fixed
- The device helper's `restore` now removes, by name and listed, the backups the script writes in a session (`<data file>.bak` to `.bak.9`, `scenes.data.kept` to `.kept.9`, `scenes.data.bak.dropped`) instead of refusing after the sets were loaded; any other unknown file still refuses.
