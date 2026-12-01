### Fixed
- The scene meter waits for a delay clear to end before it plays the next scene, so a scene that shortens the delay keeps its first echoes (#1335).
- The scene meter fails with one line naming the slot and the file when it cannot read a normalized sample, rather than measuring it at the wrong gain (#1335).
- The scene meter takes a gap between a long delay's echoes for sound, not silence: the output counts as silent only once it has stayed quiet for longer than the delay time, so leftover echoes no longer spill into the next scene's reading (#1343).
