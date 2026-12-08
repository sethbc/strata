### Changed
- Device rig notes: the saved evidence that now reads NOT YET (17.1, 7.5, 6.1, 12.2) is listed as owed on the device with the step to run again for each (no behavior change) (#2034).
- Device rig: writers the safety sweep cannot see are listed by hand in their own table, and `link_clock`'s two empty-slot refusals are pinned by a test (rig tests only, no behavior change) (#2046).
- Device rig: the safety test's labels for #1388's probe name both steps that send it, `load_steps` and `load_steps_proof` (rig tests only, no behavior change) (#2043).

### Fixed
- Device rig: a sliced Link run that ends before its capture records the board leaves 12.2 FAILED (its broken engine) or NOT YET, never an older build's PASSED, even when its `final.json` is truncated or empty (#2031).
- Device rig: a 12.2 `final.json` with no `runs.json` entry holds 12.2 at NOT YET only while it is not shown older than the chosen capture, by its own date and its file's time, and its line says how to clear it (#2031).
- Device rig: a soak whose in-band xrun reads failed leaves 6.1 NOT YET, naming the failed reads, live and on its rejudge, never "xruns 0" (#2032).
- Device rig: 6.1 counts the xruns of a soak's first interval, and a failed read at the soak's start leaves the xruns unread (#2051, #2032).
- Device rig: 7.5 judges only a take its step saw ending in slot 8, never audio the slot held before. It fails only on a canceled take, or when sclang answers after the take's expected end with no report for it. A saved 7.5 reads NOT YET until `step save_take` runs again (#2033).
- Device rig: 6.1 counts a long save only when the soak saw it queued and then written, never one Strata refused or the engine failed (#2050).
- Device rig: a set-aside window is known by its kept folder's identity as well as its day-dated name, so a window reopened the same day never takes the last one's file backup (#2042).
- Device rig: a set-aside window listing the device answers in any other form (an error, a find without `-printf`, nothing at all) is refused and quoted before anything is kept, moved or put back, never read as no window open, and the identity read is logged (#2042).
- Device rig: `step tier` and `step proof6` force the tier only inside the set-aside window, in its first-run folder, and put the setting back only in the window it was kept in, never into the player's performance.data (#2049).
- Device rig: a `tier-original.json` kept before #2049 is never applied; its line says where it was kept only when the file's time is corroborated by its run's own `tier forced` line, never says to delete the file, and otherwise says it cannot tell (#2049).
- Device rig: a sliced Link fixture killed before it saved its file backup's record no longer leaves its owner file stuck: its receipt records the window first (#2045).
- Device rig: with another set-aside window open, the file backup recovery's two log lines call the live folder that window's first-run folder, never the player's (#2044).
