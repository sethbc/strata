### Fixed
- A voice whose sound has ended now starts again at its new dry level from the first sample, so a stopped voice turned to 0% dry (or given a scene at 0%) no longer leaks dry sound for 50 ms when it restarts. Dry edits while a voice sounds, its release included, still fade over 50 ms (#1835).
