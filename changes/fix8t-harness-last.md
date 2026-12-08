### Fixed
- The tests that scan the tracked files skip a file deleted from the tree but not yet removed with `git rm`, through one shared helper, instead of stopping with a "No such file or directory" error (#2075).
- The docs test that refuses removed engine commands in the maintained docs also catches a command named without a parenthesis (`engine.voiceOn`), so a removed command's prose mentions fail too (#2081).
