### Fixed
- A factory set or PSET load over unsaved scenes no longer refuses once all nine `scenes.data.bak` names are taken: one old backup is removed to make room (an exact copy first, else the oldest), the later ones move down a name, the new one is `.bak.9`, and the hint row says `old scenes backup removed` (#1385).
