### Changed
- Tests: a reverse or ping-pong loop cut by a length below the step it played last is checked to start again inside the cut loop (#1970).
- Tests: a ping-pong loop of one step, made by two keys on one step or by a length cut, is checked to stay on its step (#1981).
- Tests: two loop keys both past a voice's length are checked to leave an armed latch armed (#1982).
- Removed two unused sequencer helpers: the loop's `end_loop` and the picker's list of move names (#1972).
- The sequencer's notes and code comments name the three tests that read the clock's live beat after a wake, the delayed-delivery chain link among them, and why (#1996).
- The step modes' notes name `replace_whole`'s and the pulse length's unconditional gate-rule sends, and say a rolled hit on a move voice keeps its level as its velocity (#1995).
