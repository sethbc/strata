### Fixed
- The delay sync test of turning sync off under modulation now delivers a modulated time before the sync, so it fails if sync off sends the stale delivered time (#1961).
- A delay sync test now changes the feedback, mix or ping-pong the engine has without a send and needs a synced, modulated delay to resend it (#1985).
