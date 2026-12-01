### Fixed

- An FM voice at center, its default pan, plays at 3.9.0's level again (the hard-pan fix had made it 6 dB quieter); panned hard left or right, its open side is now 6 dB louder than in 3.9.0, and the other side is silent.
- Changing the source of an envelope routed to a fast setting while it holds a level fades that level out over 20 ms instead of stepping it, so a voice's level no longer clicks.
- A looping envelope routed to a slow setting stays in step with the same envelope on a fast setting: both now take each cycle's few extra milliseconds as the engine does.
- The engine check's save-restart fixture starts a writer again on fresh ports when another program took its port, and reports running out of ports as that, not as a lost save.
- Moving an envelope routed to a fast setting to another voice or setting while it holds a level fades the setting it leaves over 20 ms instead of stepping it.
- Moving an envelope routed to a fast setting to another voice or setting brings its level into the new setting over 20 ms instead of stepping it there.
- Two quick changes to an envelope routed to a fast setting no longer cut the first change's fade short: the second waits for it.
