### Fixed
- A position key, a bookmark recall or BUFFER's `bm` while one-shot slices play no longer ends them early: their passes restart with the scan the jump restarts (#1334).
- A one-shot note and the playhead on a voice whose slot gets a new file or a take now count the time before the change at the old slot length, so the note ends where the engine's scan does (#1336).
