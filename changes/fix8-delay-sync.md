### Changed
- The delay sync test of turning sync off under modulation now delivers a modulated time before the sync, so it fails if sync off sends the stale delivered time (no behavior change) (#1961).
- A delay sync test now changes the feedback, mix or ping-pong the engine has without a send and needs a synced, modulated delay to resend it (no behavior change) (#1985).
- The FX hold tests now check every LFO destination's key and resolved param, and the macro catalog, for the freezes and the clear, so a freeze or the clear made modulatable fails them (no behavior change) (#1983).
- The delay sync notes and comments name the FX grid page's time fader, on every grid, instead of the 256's, and a test checks that a sync set off the grid repaints that page at once (no behavior change) (#1963).
- The FX page's notes name `set_binary_param` for K3's bypass toggle, as the page does (no behavior change) (#1964).
- The mutation notes say the drift tick follows every grid pane with fader lines or a signature, on every layout, and redraws only when what they show changed, instead of the 256's faders page on every tick (no behavior change) (#2006).
