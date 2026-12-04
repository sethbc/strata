### Fixed
- The final command check follows an unconfirmed voice start until judgment, so an idle voice recovers a missing synth and retains one whose start notification arrived late (#1550).
- A lost buffer load is still recovered if its first check answer was lost. A newer load, clear or recording takes precedence (#1551).
- New voice, global and buffer command losses remain visible across a check-number wrap until Lua acknowledges the current repair (#1639).
