### Fixed
- The device helper's `restore` now removes, by name and listed, the files a session's factory set and PSET loads write beside `scenes.data` (`scenes.data.bak` to `.bak.9`, `.kept` to `.kept.9`, `.dropped`) instead of refusing after the sets were loaded; any other unknown file still refuses.
