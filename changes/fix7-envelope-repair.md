### Changed
- The modulation walk's check again catches Lua's envelope model held above zero on one voice after its run, within the longest run the settings seen since the hit allow (a test change, no behavior change) (#1899).

### Fixed
- After the engine check repaired the envelope routes, an older route value that had waited for send room no longer lands after the repair and briefly moves an envelope back to its old destination or depth (#1897).
- An envelope route held back for its fade no longer takes one of the twelve modulation sends a step when it was marked just before the engine check's repair, so another value no longer waits a step (#1898).
