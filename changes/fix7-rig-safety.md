### Fixed
- Device rig: the soak and every step that loads a factory set or loads, records into, saves or clears a buffer slot refuse to run outside the rig's set-aside window, so they never rewrite a player's data, and a file backup kept inside a window is never put back once that window has closed (#1792).
- Device rig: softcut's mix level and every sclang hook the rig removes count as put back only when the device acknowledges it, and a run refuses to start while an earlier run's outside state cannot be put back (#1796).
- Device rig: the save bench, the first run's voice watch and the reverb CPU window's xrun counter wrapper come out when their step raises or a script load cuts it short, and a run's start removes what a killed run left of them (#1793).
- Device rig: a set-aside window that crosses midnight is closed by the rig's restores through device.sh's two-step form for an earlier day, only for the kept folder the rig set aside (#1794).
- Device rig: a killed Section 4 run's kept files come back after a script load, with the lost parameter restore logged, instead of blocking every later step that keeps files (#1795).
- Device rig: after a killed socket trace and a script load, the trace's removal leaves the new engine's command functions in place instead of putting the freed engine's back (#1797).
