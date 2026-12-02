### Fixed
- Held extra notes on a buffer voice switched from wrap or bounce to one shot now end where the engine's one pass does, instead of holding their slots and the note pool until their keys are let go (#1367).
- A one-shot note and the playhead on a voice whose slot reads empty for a while (a load before its length arrives, a clear, a replace take) now keep counting at the slot's last length, as the engine's scan does, instead of stalling, so the note ends where the engine's pass does (#1368).
- A slice held as a buffer voice's own note (the slices option one) on a voice switched from wrap or bounce to one shot now plays once and ends where the engine's pass does, as a slice started in one shot does, instead of holding until its key is let go (#1378).
