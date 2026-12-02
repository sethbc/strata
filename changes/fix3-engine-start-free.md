### Fixed
- Loading the script again could leave no sound until norns was restarted: the engine's free left hundreds of the audio server's answers for SuperCollider to read at once, and the one norns waits for could be lost. The engine now reads them as it frees and starts, area by area, and frees with none left (#1387).
