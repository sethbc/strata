### Fixed

- If a recording command is lost, the next take on the same buffer follows its own start, end and scratch-save reports (#1549).
- An older take keeps its unsaved warning if its scratch write fails as the next recording number wraps (#1624).
- A file load that fails just after a recording ends leaves the completed take playable, and an immediate overdub starts on its recorded audio, even if its node-end report was lost (#1556).
- A synced threshold recording waits for sound at or after its beat. An earlier hit no longer starts or cancels the take (#1566).
- A recording from an external controller and a scripted take with the same number each keep their own state and scratch-write reports (#1625).
- Completed takes survive a missing start and end, a lost stop-fade completion and a damaged long-file load. Delayed load checks and successive overdub/stop gestures keep their original ownership and order (#1626, #1627, #1628, #1629, #1631).
- Preserve a newer file load when a threshold recording and an overdub overlap its ownership check. Engine teardown closes long input files and their stages even while their tree reply is pending (#1635, #1636). A late decode failure leaves a queued overdub that has since started intact (#1642).
