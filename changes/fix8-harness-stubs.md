### Fixed
- The test stubs of softcut, crow and OSC refuse the arguments norns refuses (a wrong type, a missing argument, an OSC address that is not `{host, port}`), with norns' errors, so a call that would fail on a norns fails its test (#2004).
- The changelog fragment rule says what work does: each branch has one fragment named for it (a follow-up package on a landed branch extends it), and a landing pull request carries its packages' fragments; the fragment check also refuses a folder or a name no branch could have in changes/ (#2003).
