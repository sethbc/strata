### Changed
- The slices page now says what to do when a slot's `stretch [peaks]` does not clear: where the failed waveform write is named, and that loading the file again or recording into the slot writes it again, while a save does not (documentation only, no behavior change) (#2069).

### Fixed
- The engine gate confirms a voice's source only on a clean command check, never on one answered while the voice's start is still pending, so a source switch after such a check sends its full set again (#1933).
- A scene fade or a morph that moves a sliced Stretch voice's grain size, density, master density or scan no longer asks the engine to prepare the voice's tables again every few steps: the voice is withheld (`stretch [mod]`) while the move lasts and prepared once when it ends (#1935).
- A macro or a Stretch input set by hand just before a scene fade or a morph that leaves it standing no longer withholds the voice's sliced Stretch (`stretch [mod]`) for the whole fade (#2070).
- Under latch, a MIDI key let go anywhere on the morph keeps its pitch, and each later turn of the morph moves the voice's own pitch by its share of the way toward the scene it turns to, instead of leaping from the key's pitch to the morph's at the next turn (#1932).
- A held MIDI key keeps its pitch when the voice is switched by hand back to the buffer it was played on after a scene had put it on its synth, instead of playing the scene's stored playback rate (#2016).
- A held MIDI key keeps its pitch through a PSET load, as through a scene recall, instead of jumping to the PSET's playback rate while the rest of its chord stays (#2071).
