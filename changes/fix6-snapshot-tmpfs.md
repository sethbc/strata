### Fixed
- Loading a long file (300 s on the high tier) no longer holds up the engine for most of a second on a norns: the part of the file being loaded, and a save's and a transient analysis's temporary files, are kept in memory (`/dev/shm`) while there is room there, so the SD card never writes out files that live a few seconds, and on storage otherwise.
