### Fixed
- A save to a very long path (about 1,000 bytes, from outside Strata: its own save names are short) beside an older writer's leftover receipt could make the engine's cleanup delete a different, truncated file name: the engine now refuses any shell line too long for SuperCollider to run whole, and the save reports failed (#2095).
- A save whose destination left its temporary part exactly 1,024 bytes long reported "saved" with no file written; a save to a destination longer than about 977 bytes now reports failed (#2095).
