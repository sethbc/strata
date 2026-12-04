### Fixed

- Section 12.2 keeps a measured slice failure when a later take, Link disconnection or fixture restoration is interrupted. The rig records later cleanup errors and rethrows the original interruption (#1740).
