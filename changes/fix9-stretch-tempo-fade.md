### Fixed
- A clock tempo change (internal, MIDI or Link), or a step's lock, note or value, during a scene fade or the morph that moves none of a voice's size, density, scan or the master density no longer turns off sliced Stretch with `stretch [mod]` for the rest of the fade: the voice is prepared again at once, as with no fade running (#2129).
