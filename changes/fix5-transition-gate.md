### Fixed
- A short scene crossfade between very different scenes no longer floods the engine: its values go out within the same send budget as the morph's and the LFOs', so steps and notes played during it stay on time (a 0.5 s crossfade made them up to 0.6 s late and landed after 1.1 s); the values move in coarser steps instead, and the crossfade still ends on the scene's exact values (#1413).
