### Fixed
- A save to a file name of more than about 205 bytes is refused and reported failed at once; before, a name a few bytes longer was never reported, and from one byte more it also stopped the engine's file mover for the rest of the session (#2115).
- A save to a very long path whose temporary file the engine could not unlink after its renamer stopped no longer leaves that temporary file (as large as the saved WAV) beside the destination for good: it is removed when the save reports failed (#2116).
