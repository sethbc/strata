### Fixed
- After a file was loaded over another and settled, a slot whose later loads were lost no longer saves in buffers.data the file it held before, which the next start would have loaded: it saves the file it holds (#2112).
- A take stopped with K3 whose ended report came late no longer leaves the slot empty in buffers.data until the take's length arrives: a quit in that moment keeps the file or take the slot held before (#2107).
- A recording canceled before it started while five or more quick file loads into its buffer were unconfirmed no longer leaves the buffer naming no file for good: the length the engine reports names the file it plays, as with fewer loads (past seven, once the engine answers Strata's check) (#2132).
- A buffer whose newer file loads all failed while an older one was unconfirmed no longer saves an empty buffer in buffers.data: it keeps the last file it settled on until the engine's next length (or that older file's own reports, once Strata's check confirms them) shows what plays (#2145).
- A take stopped with K3 whose start was lost on its way to the engine no longer stays `REC` until the next command once the engine has missed three checks: Strata keeps asking while the take waits, and the engine's answer ends it (#2133).
- A buffer Strata could not name after a canceled recording, its candidate files of one length or of a length Strata cannot read, no longer waits for the player to load, clear or record: when nothing was lost, Strata's next check with the engine settles it on the file loaded last (#2147, #2148).
- A take that ended with no length Strata could read (shown waiting) no longer leaves the buffer empty in buffers.data: a quit then keeps the file or take the buffer held before, and the next start loads it (#2143).

### Changed
- BUFFER's page and the buffers notes now say what the next start loads after a resent file the engine refused while an earlier load was unresolved: the file loaded just before it, which the buffer may never have played; no behavior changes (#2113).
- BUFFER's page and the buffers notes say what the next start loads after a quit while a recording ends, when the buffer was cleared while a file was still loading: the file from before the clear, since Strata cannot yet tell whether the clear reached the engine; no behavior changes (#2107).
