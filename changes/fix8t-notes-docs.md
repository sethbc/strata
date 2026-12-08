### Changed
- A structure test now rejects a source tested as `not voice_uses_synth`, and the notes module's freeze and grain-restart hooks state their tests once each, with tests that pin a repair's restart of the own note's pass (no behavior change).

### Fixed
- AGENTS.md and the engine-sync notes name every send that reaches a stopped voice: the mute and solo's `voiceMute`, and every path of the sliced Stretch's `prepareStretch` (the scan's `settle` among them).
- AGENTS.md's buffer memory rule names the high tier's FFT buffers.
- The state-and-voices notes say every live source change of a running voice pitches a held MIDI own key again before its sync, not only a switch between two buffers.
- The engine notes' `setVoiceType` row says a note already `\stream` before the switch is left, and a `\voice` note restarted under a hold freeze becomes `\stream`.
- The technical and sequencer pages give the engine gate's bound for a step behind a seven-voice recall: up to 0.32 s late, not 0.3 s.
- The technical page says when the engine gate asks for its counts: about a second after a burst's first message, once everything queued has gone, so after a long burst at its end.
- The 4.0 decisions record the raised engine LFO and stage memory limits, why, and what they cost if wrong.
