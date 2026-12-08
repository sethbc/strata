### Changed
- The factory tool's test of its one range reader fails if `verify.lua` keeps a copy of `recipe.range_of`, however the copy is written (no behavior change) (#2082).
- The cuts render test compares the shipped samples byte for byte only on sclang 3.14.1 itself, and skips that comparison on a release candidate or development build of it (no behavior change) (#2078).
- The unit test runner's shards weigh the device rig's test file at its measured time, so the shard that runs it no longer also takes half of the other files (a test change, no behavior change) (#2085).
- The test suite's engine stub reads `prepareStretch`'s size and density limits from the engine source, so it follows the engine if they change (a test change, no behavior change) (#2086).
- A test of the engine stub's check answers replays only states the engine can be in, so a more faithful stub no longer fails it (no behavior change) (#2063).
- A test runs the modulation walk's own "fade crossed" step and fails if it stops reading the envelope times before its recall (no behavior change) (#2068).
- The unit test runner's shards weigh the factory tool's three slow test files at their measured times (a test change, no behavior change) (#2089).

### Fixed
- The factory tool's `verify.rules` names a `set.params` line of a choice param holding a fraction, or of an on/off param holding anything but 0 or 1, which the load would change, instead of passing it to a read-back that blamed the set's first scene (#2083).
- The factory tool's WAV reader refuses a first frame or frame count that is not a whole number, instead of returning values read across two samples (#2084).
- The factory tool's `verify.rules` holds a set's scene entries of choice and on/off params to the same rules as its `set.params` lines: a fraction on a choice, or anything but 0 or 1 on an on/off param, is named (#2091).
