### Fixed
- The tests that scan the tracked files skip a file deleted from the tree but not yet removed with `git rm`, through one shared helper, instead of stopping with a "No such file or directory" error (#2075).
- The docs test that refuses removed engine commands in the maintained docs also catches a command named without a parenthesis (`engine.voiceOn`), so a removed command's prose mentions fail too (#2081).
- `docs/checks.md` names the four unit files whose shard weights a test requires, the rig's measured 270 s and the shares it gives, and how a new slow file gets its line (#2085, #2089).
- The engine stub's notes say where its `prepareStretch` size and density limits come from: the engine's own clips, read from its source (#2086).
- The 4.0 decision on the engine LFO's memory limit records its second rise, to 13 KB, for the shape-change glide (#2052).
- The changelog fragment check fails, naming where, when git cannot list changes/ (no git, or outside a repository), instead of passing with no fragment read (#2099).
