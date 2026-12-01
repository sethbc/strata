### Fixed
- A position key, a bookmark recall or BUFFER's `bm` while one-shot slices play no longer ends them early: their passes restart with the scan the jump restarts (#1334).
- A one-shot note and the playhead on a voice whose slot gets a new file or a take now count the time before the change at the old slot length, so the note ends where the engine's scan does (#1336).
- A one-shot slice on a voice whose position an engine LFO or an envelope route moves now ends where the engine's level does, taking the LFO's offset and modeled value (its offset alone for a random shape) and the route's envelope into account (#1337).
- A lifted one-shot slice no longer counts as ended early when its voice's slice region is cleared or changed while it plays (turning the slices option off, a step's slice ending): its pass restarts with the scan the change restarts (#1344).
- A scene recall that changes only a running buffer voice's type no longer restarts its scan behind the playhead's back: the unchanged slice region is not sent again (#1347).
- A lifted one-shot slice no longer counts as ended early when a step retriggers its voice while it plays: its pass restarts with the scan the retrigger restarts (#1347).
- A held note on a one-shot voice switched to another slot, or from its synth to a slot, now ends where the engine's restarted note does, not early with a cut or never (#1349).
