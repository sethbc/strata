### Fixed
- When the engine check repairs a voice that missed commands, the voice keeps what the player was doing (#1869). A frozen voice's held note stays at its pitch. A held scan stays held, and a glide goes on. The last recalled bookmark and a pending voice type are kept. A panic still stops a voice that a latched MIDI note started, and a release-mode slice still stops the voice at its end.
