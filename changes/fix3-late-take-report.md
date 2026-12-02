### Fixed
- A recording that the engine starts late, after the script had given up waiting for it (a replace take, or an overdub of an empty slot, on a heavily loaded system), is now shown recording and then keeps its audio: the slot no longer shows empty while it records, and an overdub no longer ends up shown empty over the audio it recorded (#1382).
