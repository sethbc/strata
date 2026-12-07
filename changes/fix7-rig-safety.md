### Fixed
- Device rig: the soak and every step that loads a factory set or loads, records into, saves or clears a buffer slot refuse to run outside the rig's set-aside window, so they never rewrite a player's data (#1792).
- Device rig: softcut's mix level and every sclang hook the rig removes count as put back only when the device acknowledges it, and a run refuses to start while an earlier run's outside state cannot be put back (#1796).
