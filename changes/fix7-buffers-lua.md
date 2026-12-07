### Fixed
- A buffer load lost on its way to the engine and then refused when sent again leaves the slot as it was: its file (or unsaved take, with its settings) stays named, and buffers.data keeps that file (#1875).
