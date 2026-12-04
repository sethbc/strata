### Fixed
- Loading, clearing or recording into a buffer takes precedence over a delayed retry of an earlier clear or stop on that slot.
- A delayed loss report for an earlier recording leaves the newer take and its timer running, so K3 still stops it.
- Analyzing or saving a slot leaves an earlier lost load or stop eligible for its retry.
