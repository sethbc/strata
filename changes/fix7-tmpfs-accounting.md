### Fixed
- Concurrent loads, saves and onset analysis now reserve RAM for temporary files before their samples are written. The next engine start cleans up dead engines’ markers and older temporary files, and stalled server writes have a bounded cleanup queue.
- A failed save now cleans up a channel whose write arrives after the server times out.
- Onset analysis reports a failed channel submission and cleans up any audio the server writes later.
