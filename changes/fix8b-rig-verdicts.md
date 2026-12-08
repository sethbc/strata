### Fixed
- Device rig: a sliced Link run that ends before its capture records the board leaves 12.2 FAILED (its broken engine) or NOT YET, never an older build's PASSED (#2031).
- Device rig: a soak whose in-band xrun reads failed leaves 6.1 NOT YET, naming the failed reads, live and on its rejudge, never "xruns 0" (#2032).
- Device rig: 7.5 judges only a take its step saw recording and ending in slot 8, never audio the slot held before; a saved 7.5 reads NOT YET until `step save_take` runs again (#2033).
