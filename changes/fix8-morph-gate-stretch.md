### Fixed
- The engine gate confirms a voice's source only on a clean command check, never on one answered while the voice's start is still pending, so a source switch after such a check sends its full set again (#1933).
- A scene fade or a morph that moves a sliced Stretch voice's grain size, density, master density or scan no longer asks the engine to prepare the voice's tables again every few steps: the voice is withheld (`stretch [mod]`) while the move lasts and prepared once when it ends (#1935).
- Under latch, a MIDI key let go while the morph stands between scenes hands the voice's own pitch back to the morph at the release, so the morph's next small turn no longer makes the pitch leap from the key's to the morph's (#1932).
