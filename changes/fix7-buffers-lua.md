### Fixed
- A buffer load lost on its way to the engine and then refused when sent again leaves the slot as it was: its file (or unsaved take, with its settings) stays named, and buffers.data keeps that file (#1875).
- SETUP's restored count includes a restored buffer whose load was lost on its way to the engine and sent again (#1876).
