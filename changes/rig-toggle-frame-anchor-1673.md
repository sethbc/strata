### Changed

- The device rig places a reverb tail’s measured fall against the voice stop and the applied freeze release on the recording’s frame clock.

### Fixed

- Section 16.3 keeps the original timing-channel WAV if analysis or publication fails, including when a gap in the recorded marker prevents the rig from placing events on the WAV clock. Retrying the step archives that recording under its usual timestamped name.
