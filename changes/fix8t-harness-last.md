### Fixed
- The tests that scan the tracked files skip a file deleted from the tree but not yet removed with `git rm`, through one shared helper, instead of stopping with a "No such file or directory" error (#2075).
