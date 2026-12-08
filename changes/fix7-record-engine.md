### Changed
- The record area's engine notes now name all four recording commands, both ways a take gets its record number, and the area's whole state and constants (no behavior change) (#1831).

### Fixed
- A recording armed by level, or one recording or stopped while the server is busy loading or saving other slots, is no longer reported canceled when the engine's check of it goes unanswered: the engine asks again and keeps the take (#1830).
- A recording near its end is no longer cut short and kept, instead of canceled by a failed load or replaced by an overdub, when the engine's check of its node had to wait behind many others (#1810).
