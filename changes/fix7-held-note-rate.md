### Fixed
- A held MIDI key keeps its pitch, beside the rest of its chord, whenever the voice's source or root key changes: a source change of any kind, a scene recall, fade, morph or voice preset that switches the source, an edit of the file's key, or a load into its buffer (#1888).
- A scene recall that moves a voice holding a chord to a buffer with another root key plays the chord at the new root at once, never at the old one while the rest of the recall is sent (#1824).
