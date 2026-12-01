### Added
- The factory build tool checks a toured set's fades (#1346): for a set whose scene sequencer is on, every step of its tour, the wrap included, fails a voice that changes type while it runs (a cut) and a voice that runs on one side of the step whose faded values differ between the two scenes. `build`, `pack` and `amend` fail on it like the other rules.
