### Fixed
- A one-shot slice note now ends where its sound does: with `pos` above 0, scanning backward, or scrubbed back past its start, it no longer holds its slot, the note cap or the voice for a whole slice after it went silent (#1288).
