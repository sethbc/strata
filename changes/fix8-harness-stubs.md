### Fixed
- The test stubs of softcut, crow and OSC refuse the arguments norns refuses (a wrong type, a missing argument, an OSC address that is not `{host, port}`), with norns' errors, so a call that would fail on a norns fails its test (#2004).
