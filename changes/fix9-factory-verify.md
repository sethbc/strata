### Fixed
- The factory tool's verify names a `v<i>_freeze_mode` line or scene entry holding a fraction (which norns floors) or no number, as it does for every other option param: the standard tier's exemption for that param now lifts only its range, and the standard tier's read-back compares the line as that range clamps it instead of skipping it.
- The factory tool's verify refuses a `v<i>_freeze_mode` line or scene entry past the high tier's options (a freeze mode of 3), naming the line and the high tier's range, where before only the read-back caught it, blaming the scene; spectral (2) still passes.
- The factory tool's verify refuses a scene's number entry holding a fraction (a tempo of 120.5, which a recall plays while SEQ shows 121), and a line or scene entry of a control that steps by whole numbers holding a value off its step, which norns would round.

### Changed
- The factory tool's verify names the rule of every problem its rules report, and lists every rule it checks; the shipped-sets test breaks each rule alone, and a rule added without a name fails the tests. A sample refused for its bit depth is now reported under the bits rule. The problems' texts are unchanged.
