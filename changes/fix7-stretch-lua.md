### Fixed

- Sliced Stretch keeps an unlocked voice in tune while scatter moves only its cutoff or level: only scatter on pitch, position or size withholds the correction.
- Sliced Stretch keeps a slot of one slice in tune at another tempo, as it does a slot of two or more.
- An LFO on a macro, or a scene fade or the morph moving a macro, that moves a sliced Stretch voice's grain size, density, pitch or position withholds the correction while it moves, instead of switching it on and off at each step and changing a held note's tone midway.
- VOICE's `follow` row reads `stretch [<cause>]` while a sliced voice's Stretch does not apply, naming the first condition that fails (`peaks`, `tempo`, `scan`, `frozen`, `held`, `grain`, `window`, `mod`, `density` or `rate`), and the Slices page lists every condition, with any modulation of the named inputs, not only strong modulation, withholding it.
