### Fixed
- A one-shot buffer voice started, switched onto its slot, or given a note while the slot reads empty (a load before its length arrives, after a clear, during a replace take) now waits for the audio and plays its pass from when the length arrives, instead of staying silent; the playhead and the note's end follow it (#1379).
