### Fixed
- An engine LFO whose node starts again after a rate change, with no sync from the script since, continues the phase it had instead of jumping to one counted at its old rate (#2027).
- An engine LFO moved to another voice or destination with a new shape in one step plays the phase the LFO page shows, where it restarted from 0, and the channel it leaves fades out without a jump (#2026).
- A sliced Stretch note started on a voice within 20 ms of an engine LFO moving off its pitch, position or size no longer takes its correction table while the LFO's fade still moves the voice (#2020).
- An envelope route moved off a voice that has just left scatter no longer cuts short the wait before a sliced Stretch note on that voice takes its correction table, so scatter's half-second glide still holds it off (#2021).
- An engine LFO given a new shape and synced within 20 ms of a move no longer jumps on the voice it plays: the new shape starts at the synced phase instead (#2088).
- An engine LFO moved with a new shape, stopped and started again within 20 ms (edits sent together after a busy moment) keeps its phase instead of starting again from 0 (#2087).
