### Changed
- The engine check's area times in the workflow, and every statement of their sum, are measured again on SuperCollider 3.13: 2467 s, about 41 minutes, the slowest shard about 457 s (no behavior change) (#2007).

### Fixed
- A save to a very long path (about 1,000 bytes, from outside Strata: its own save names are short) beside an older writer's leftover receipt could make the engine's cleanup delete a different, truncated file name: the engine now refuses any shell line too long for SuperCollider to run whole, and the save reports failed (#2095).
- A save whose destination left its temporary part exactly 1,024 bytes long reported "saved" with no file written; a save whose temporary part would pass 1,023 bytes (a destination over about 976 to 978 bytes, falling as a session saves more) now reports failed (#2095).
- A load of a path exactly 1,024 bytes long loaded the file at its 1,023-byte prefix instead, reported as loaded; a load whose path passes 1,023 bytes now fails, reported, the slot unchanged (#2102).
- A save to a destination near the path limit whose temporary file could be neither renamed nor removed after its renamer stopped was never reported; it now reports failed, and a second way of deleting clears that temporary file (as large as the saved WAV) unless its folder forbids deleting (#2103, #2116).
