### Fixed
- A factory set or PSET load over unsaved scenes no longer refuses once all nine `scenes.data.bak` names are taken: one old backup is removed to make room (an exact copy first, else the oldest), the later ones move down a name, the new one is `.bak.9`, and the hint row says `old scenes backup removed` (#1385).
- Loading Strata over itself no longer prints a drift metro error (`invalid paramset index: v1_grain_pitch`) or `bad argument #1 to 'resume'` lines in maiden: cleanup now stops every metro and clears its handler, and ends every clock, before it writes its files (#1384).
