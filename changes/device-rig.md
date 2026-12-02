### Added
- A device rig for developers (`test/device/rig.sh`): runs the hardware check on a real norns with nobody at it, through the REPLs, recordings of its output and screenshots, and writes a result for every item, each computed from its evidence; on demand only, never in the suites or CI.

### Changed
- The factory helper (`tools/factory/device.sh`) logs in as `$STRATA_NORNS_USER` when it is set (norns' own `we` otherwise), as the device rig does.
