### Changed
- The IO page's comment for `edit` sits above `edit` again, not above `turns_finely` (no behavior change) (#2114).
- The sequencer's wake rule names every live-beat read of the clocks (`keep_count`'s offset, `resume_may_be_posted`, each clock's first `last_sync` and each event's `beat` among them) and why none judges a wake, as `at_beat`'s and `wait_for`'s comments now say (no behavior change) (#2126).
- The voices grid page's FL comment says a page, side or half change of its pane, or the port's forget, ends its fill hold as its release does (no behavior change) (#2127).
- The delay sync notes give its real place in the include order and in the fx group, after `delay_to_reverb` and before the FX hold's and shimmer's params (no behavior change) (#2128).
- The factory notes give the true reason a load's `.bak` is not a kept scenes copy (a first run's own load makes none), and the window, a power cut during a load, in which the player's scenes are only in that `.bak` (no behavior change) (#2130).
- `docs/status.md` gives the real-time memory figures the memory notes give after #2052, and the stage's limit of 42.5 KB (no behavior change) (#2124).
- The #2013 changelog line says what the resend of a load lost with its recording does since #2041 (no behavior change) (#2122).
- Every changelog fragment puts a test, note, user page or comment change under Changed and says it changes no behavior, and the fragment rules say so (no behavior change) (#2123).
- The factory notes say what a fresh card on a read-only mount does: with no `data/strata/` folder every kept name is free, and its first run stops at the marker write with the `factory file not saved` line; the `could not be looked up` line is a card whose folder exists (no behavior change) (#2138).
