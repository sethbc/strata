### Fixed
- A slice cut stored within 10 ms of the audio's end (from 3.9.0, or made on a longer load) no longer makes every other add, delete and nudge of the file's cuts fail with `too close`; it stays and plays until it is deleted or the slices are remade.
