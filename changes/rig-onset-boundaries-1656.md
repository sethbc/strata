### Fixed

- The transient timing check records hits and modulation updates on the same system clock as the slice editor, so it can distinguish events near the start or end of an analysis.
- Retrying an interrupted transient timing check now counts each hit and modulation update once.
