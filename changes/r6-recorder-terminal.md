### Fixed

- When a completed take’s start report was missed, the slot keeps its new recording and the next overdub or loop uses the correct audio (#1685).
- An overdub into an empty slot remains playable when its final length arrives after the recording has ended (#1690).
- A synced replacement waits for its own length when its end arrives before its start and length reports (#1691).
- A stopped armed recording keeps the take the engine confirms after its local timeout (#1692).
- Folder fill skips a completed overdub while its final length is still pending, including when its scratch write failed (#1693).
