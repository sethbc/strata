### Changed
- The device rig's notes give #1404's cause on a norns: a 300 s load's snapshot passes the kernel's dirty threshold, the SD card starts writing it out, and sclang waits behind that write-out in the snapshot's delete or a cold source's reads.
