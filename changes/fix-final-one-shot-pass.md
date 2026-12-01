### Fixed
- A one-shot slice note now ends where its sound does: with `pos` above 0, scanning backward, or scrubbed back past its start, it no longer holds its slot, the note cap or the voice for a whole slice after it went silent (#1288).
- A freeze, a scan hold, an arc glide, a scan edit or modulation, a tempo follow change, a loop change or a recall that changes only the synth type, landing between two steps, or while the clock runs late, no longer moves a one-shot slice note's end or the playhead by the time since the last step: the time before the change counts at the old speed (#1302).
- Changing a running buffer voice's synth type no longer lets go of its scan hold (a grid hold key still down, the arc's) or stops its arc glide (#1289).
