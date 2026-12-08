### Fixed
- A test now holds that a port a menu close's departure releases and a device then moves onto settles once, so MIDI out never sends a zone's setup twice there (#1948).
- Tests now hold the MIDI ports' two remaining "Must not break" rules: a hot-plug handler called again from inside itself returns at once (a wrapper kept by a second start would otherwise loop), and `listen`, `on_change`, `on_claim`, `on_settled` and `claim` refuse a bad name or function; the ports' notes now say that a wrapper installed with no cleanup before a second start is kept like a found handler (#1988).
- A test now holds that a scene recall sends no program change to a port a remote grid holds, the one message only `send`'s own check keeps off such a port (#1989).
- The tape loop's start step is gone: nothing could turn `tape loop` on before it ran, since neither Strata nor norns reads a PSET at start, so it never started the loop; a PSET read or an edit still does (#1947).
- The tape loop's page now points to PARAMETERS > SOFTCUT (`input adc`, `input engine`, `input tape`) for norns' softcut input levels, instead of LEVELS, whose `softcut` row only sets how loud the loop plays (#1946).
- The W/ synth tests' header no longer says the ii module is missing: it says which tests use a recording double for it and which run the real module with the crow stub (#1990).
