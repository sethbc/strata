### Fixed
- A held MIDI key keeps its pitch, beside the rest of its chord: through a source change of any kind, a scene recall, every step of a fade and every move of the morph, a voice preset, an edit of the file's key or a load into its buffer (#1888).
- A scene recall that moves a voice holding a chord to a buffer with another root key plays the chord at the new root at once, never at the old one while the rest of the recall is sent (#1824).
