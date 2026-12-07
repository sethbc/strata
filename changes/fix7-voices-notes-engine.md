### Fixed
- The engine check's two failed-note-start checks wait, bounded, for the start's judgment on the server's tree to free the slot before they play the next notes, and their comments no longer credit the slot's commands with forgetting a failed start (#1819).
- The engine no longer sets an unfrozen note's kept rate that no reader saw (`leaveStream`); its comments, the notes area's notes and the check comments name `restartNotes` as what gives a note switched to a buffer or the input its pitch (#1820).
- The engine check's Karplus DC check now measures the engine's own Karplus voice at the heavy damping it names: it sends damping 0.9 and excite 0.1 Hz after the voice's start, as Lua does, and reads them back from the running synth first (#1817).
- The Karplus voice's fourfold pluck gain is a named constant, `karplusPanGain`, and the voices notes name it with the FM voice's `fmPanGain` as the only constant gains on a voice's stereo panner (#1811).
- The voices notes list the Formant voice among the voices whose synthesis passes through the subsonic blocker (#1812).
- The voices notes say that a voice whose start failed or whose restart was refused is reported by the engine gate's next check and repaired by Lua, not left until the player's next start (#1818).
- The engine's list of the controls it owns explains `initialDry` and the five Stretch table controls, and the voices notes name every control that list holds (#1821).
- The types notes describe the saw check's stereo detune direction check (#1814).
- The notes area's notes describe which note commands bind or detach a buffer note's sliced Stretch table, and when (#1822).
