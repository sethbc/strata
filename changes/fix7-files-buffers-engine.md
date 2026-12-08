### Changed
- The engine's load no longer carries write-failure checks that could never fire: a load whose temporary copy a full disk cuts short fails at the copy's read-back, as before, with `load snapshot is missing or short` in the console (no behavior change) (#1825).

### Fixed
- A memory folder (`/dev/shm`) that another program fills after Strata starts now fails at most one save or slice analysis: the following ones keep their temporary files on the norns' storage and succeed, until a new measurement a minute later finds room there again (#1827).
- Saving a buffer longer than 16 s, or ending a recording that long, no longer delays commands, hits and LFO sends while its two temporary files are deleted: a separate process deletes them, as a long slice analysis already did (#1828).
- Strata's start no longer deletes a `.part` file of your own in `dust/audio/strata/` or its `scratch/` folder: it removes only the unfinished files its own saves, takes and loads leave there, and the technical page now says what it cleans up (#1928).
