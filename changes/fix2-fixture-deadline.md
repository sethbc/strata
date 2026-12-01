### Fixed
- The engine check's files area stops a save-restart fixture that misses its deadline, with the sclang and scsynth writers it started, before it goes on, so a stuck fixture no longer holds ports or keeps the run open after the check ends (#1342).
