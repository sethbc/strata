### Fixed
- A save to a file name of more than about 205 bytes is refused and reported failed at once; before, a name a few bytes longer was never reported, and from one byte more it also stopped the engine's file mover for the rest of the session (#2115).
- A save, scratch take or waveform file whose rename waited on an engine file mover that had stopped answering is reported within 30 seconds: failed, with its temporary file deleted where the folder allows, or saved if the file had already landed; before, it could wait for the rest of the session. Later saves keep working through a fallback (#2106).
- An engine LFO whose shape and rate change together just after a move (within its 21 ms fade, as a scene recall or morph can send them) keeps the phase the LFO page shows; before, it started up to a large part of a cycle off (0.42 of a cycle from 0.5 to 20 Hz) until its next sync (#2118).
- A save to a very long path (a file name and folders of about 1,000 bytes together) still being moved into place when Strata closed left its temporary file beside the destination, so every later save to that path failed; the temporary file is now deleted unless its folder forbids deleting (#2150).
- The start's cleanup also removes the empty acknowledgment and failure files Strata 3.9.0 left beside an interrupted save or scratch take in the audio folder, as 3.9.0 itself did (#2140).

### Changed
- The engine's modulation notes say a held shape change's new LFO node rises from 0 in a 20 ms line, as the code does; this changes no behavior (#2119).
- The engine's memory notes give the UGen counts the grain defs, the voice stage and the engine LFOs have now (196, 296, 178 and 32-44), with the older ones marked by release; this changes no behavior (#2117).
- The engine's waveform notes name the check that drives each row of the mover's state table, and list the rows no check drives; this changes no behavior (#2141).
- A docs test now finds every statement of a full engine check run's minutes in the tree and holds each to the area times' sum, and another holds each area time the engine notes quote to the workflow's table; this changes no behavior (#2134).
- The engine's modulation, reverb, shimmer, delay, envelopes and structure notes quote the workflow's area times; the envelopes notes no longer misstate the table; this changes no behavior (#2142).
- The engine check's area times are measured again with round 9's checks: 2480 s in all (2467 s before), the slowest CI shard 465 s, under its 570 s; the default timeout keeps its 3900 s; this changes no behavior (#2106, #2115, #2116, #2118, #2140).
