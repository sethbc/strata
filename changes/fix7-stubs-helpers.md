### Changed
- The test harness's engine stub answers a check negatively while a voice's start is not yet judged, as the engine does, so the engine gate's re-check after a pending start runs in the off-device tests (a test change, no behavior change) (#1851).
- `test/cairo_fixtures.lua` removes the temporary folder it makes, when the dump ends and when it fails (a test change, no behavior change) (#1852).
- The test helper `h.tabutil_text` writes its scratch file inside the run's temporary folder and removes it even when the save fails (a test change, no behavior change) (#1853).
