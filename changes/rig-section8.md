### Added
- The device rig checks SETUP's high-tier slot length and measures a 300-second file's start change on a Pi 4, including audio at the new offset and engine responsiveness.

### Fixed
- The file-start check protects saved sample settings and reports each cleanup result. The SETUP check verifies the visible memory or pending note and restores the original scroll position (#1453, #1455, #1456, #1457).
- Device checks stop on an unreadable backup or missing acknowledgement and recover a confirmed original or absence before retrying (#1480).
- File-start cleanup restores the original samples file after pending writes settle, completes the remaining restorations after an interrupt, and keeps a proved wrong offset visible alongside cleanup errors (#1453, #1456, #1487).
- The device rig confirms a complete backup set before changing files. A failed preflight leaves later user files alone, and retrying a partial restoration preserves edits to files already restored (#1496, #1497).
- Device-rig cleanup uses the transaction’s exact file list and preserves unrelated files after an interrupted backup or restoration (#1529).
