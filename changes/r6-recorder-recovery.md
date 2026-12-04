### Fixed

- If a recording command is lost, the next take on the same buffer follows its own start, end and scratch-save reports (#1549).
- An older take keeps its unsaved warning if its scratch write fails as the next recording number wraps (#1624).
- A file load that fails just after a recording ends leaves the completed take playable, and an immediate overdub starts on its recorded audio, even if its node-end report was lost (#1556).
