### Fixed
- A one-shot slice note now ends where its sound does: with `pos` above 0, scanning backward, or scrubbed back past its start, it no longer holds its slot, the note cap or the voice for a whole slice after it went silent (#1288).
- A freeze, a scan hold or an arc glide that lands between two steps, or while the clock runs late, no longer moves a one-shot slice note's end or the playhead by the time since the last step: the time before the change counts at the old speed (#1302).
