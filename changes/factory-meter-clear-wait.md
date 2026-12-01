### Fixed
- The scene meter waits for a delay clear to end before it plays the next scene, so a scene that shortens the delay keeps its first echoes (#1335).
- The scene meter fails with one line naming the slot and the file when it cannot read a normalized sample, rather than measuring it at the wrong gain (#1335).
