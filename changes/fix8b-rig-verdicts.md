### Fixed
- Device rig: a sliced Link run that ends before its capture records the board leaves 12.2 FAILED (its broken engine) or NOT YET, never an older build's PASSED (#2031).
- Device rig: a soak whose in-band xrun reads failed leaves 6.1 NOT YET, naming the failed reads, live and on its rejudge, never "xruns 0" (#2032).
