### Fixed
- One reply from the audio server lost on its way to the engine no longer stops a load, a save, a recording, a transient analysis, a hold's copy or the engine's start for good: the engine asks again every second and, after a few seconds without an answer, goes on or reports the operation failed, with one line in maiden (#1352).
