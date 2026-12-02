### Fixed
- Engine check: a sync whose reply the kernel dropped no longer hangs the buffers, performance or memory area until the run's deadline. Each sync there waits at most 5 s, asks once more after 1 s, and otherwise fails one check with a line naming what it waited for, and the area goes on (#1348).
- Engine check: every area, the runner's setup and its paced batches sync the same bounded way, so no lost reply can hold any shard to its deadline; a unit test refuses a bare sync in any check file (#1353).

### Changed
- Engine check: the filtered log shows each sync's retry (a `sync <area>: ... retry /sync` line), so a run shows how often a reply was lost and survived (#1353).
