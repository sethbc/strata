### Fixed
- The engine check measures the delay's real-time memory over 128 nodes, in steps of about 0.13 KB, so a reading one 0.84 KB probe step high no longer fails it with nothing changed (#1294).
- A delay time swept across the edge of a Clear's refill (by an LFO, a macro or a turned knob) no longer clicks: the delay's return and feedback fade out whenever the moving tap closes and open again only from silence (#1310).
