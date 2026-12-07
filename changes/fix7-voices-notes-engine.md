### Fixed
- The engine check's two failed-note-start checks wait, bounded, for the start's judgment on the server's tree to free the slot before they play the next notes, and their comments no longer credit the slot's commands with forgetting a failed start (#1819).
- The engine no longer sets an unfrozen note's kept rate that no reader saw (`leaveStream`); its comments, the notes area's notes and the check comments name `restartNotes` as what gives a note switched to a buffer or the input its pitch (#1820).
