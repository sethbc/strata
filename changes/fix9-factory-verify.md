### Fixed
- The factory tool's verify names a `v<i>_freeze_mode` line or scene entry holding a fraction (which norns floors) or no number, as it does for every other option param: the standard tier's exemption for that param now lifts only its range, and the standard tier's read-back compares the line as that range clamps it instead of skipping it.
