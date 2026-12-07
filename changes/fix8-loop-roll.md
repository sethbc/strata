### Changed
- Tests: a reverse or ping-pong loop cut by a length below the step it played last is checked to start again inside the cut loop (#1970).
- Tests: a ping-pong loop of one step, made by two keys on one step or by a length cut, is checked to stay on its step (#1981).
- Tests: two loop keys both past a voice's length are checked to leave an armed latch armed (#1982).
- Removed two unused sequencer helpers: the loop's `end_loop` and the picker's list of move names (#1972).
