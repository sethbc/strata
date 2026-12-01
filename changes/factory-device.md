### Added
- A device helper for contributors, `tools/factory/device.sh`: pushes a commit and draft factory sets to a norns, restarts its services, pulls a tuned preset and its audio, sends Lua or SuperCollider code to its REPL, and sets the data folder aside for the first-run check and restores it (ending the running script first, and refusing, with a message, whenever it cannot finish safely), touching only Strata's own folders.
- `test/hardware/preset_reload.lua`, the on-device measurement of reloading the current preset with 0, 8 or 16 scenes (#1272).
