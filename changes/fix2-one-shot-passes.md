### Fixed
- A position key, a bookmark recall or BUFFER's `bm` while one-shot slices play no longer ends them early: their passes restart with the scan the jump restarts (#1334).
- A one-shot note and the playhead on a voice whose slot gets a new file or a take now count the time before the change at the old slot length, so the note ends where the engine's scan does (#1336).
- A one-shot slice on a voice whose position an engine LFO or an envelope route moves now ends where the engine's level does, taking the LFO's offset and modeled value (its offset alone for a random shape) and the route's envelope into account (#1337).
