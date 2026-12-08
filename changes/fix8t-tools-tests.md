### Fixed
- The factory tool's `verify.rules` names a `set.params` line of a choice param holding a fraction, or of an on/off param holding anything but 0 or 1, which the load would change, instead of passing it to a read-back that blamed the set's first scene (#2083).
