### Fixed
- Device rig: 6.1's soak passes only over 30 minutes with two long loads and saves completed, and the soak after a reload (#1387) only over 30 minutes; a shorter soak, one whose length was not recorded or one whose loads and saves failed reads NOT YET (#1798).
- Device rig: 6.1's soak reads NOT YET, never "0 xruns of Strata's own", when the xrun counter was never read, and the live soak and its rejudge give the same verdict on the same files (#1799).
- Device rig: `rig.sh rejudge`, the offline judge steps and a live step writing a row not judged on what it measured (the post-reload soak's #1384 and #1386, `raw_loss`'s and `recall_lateness`'s #1391) leave a verdict typed by hand (`--override`) as it is instead of replacing it with the rule's (#1800); `rig.sh rejudge ITEM ... --drop-override REASON`, or an offline step with `--drop-items`, drops one on purpose, logged.
- Device rig: 17.1 fails when a voice of tide's first scene starts more than 5 s after the first or not at all (the first scene's voices read from the installed set), and reads NOT YET when the voice order or those voices were not read (#1801).
- Device rig: 12.2 is judged from the newest Pi 4 build's captures alone, and a capture that saw the engine break reads FAILED and keeps it across `rig.sh rejudge 12.2` (#1806).
- Device rig: #1382's control take proves the hold only by ending loaded with audio; an empty or unreadable control reads NOT YET and a stuck one FAILED (#1802).
- Device rig: #1387's reloads read NOT YET when sclang's DF20 count was not read on either side of a reload, never "unchanged", and no longer raise on one side unread (#1803).
- Device rig: #1389 reads NOT YET when the listing of the kept folders was not read, as 17.3 does (#1804).
- Device rig: 7.5 judges its own 16 s take's length instead of 3.3's long file, so a clean take with the MIDI half reads PROXY; an unread length reads NOT YET (#1805).
