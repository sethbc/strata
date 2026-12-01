### Changed
- Loading a factory set now ends on the set's first scene: its lowest-numbered scene is recalled at once (no fade, not held for quantize actions), so its voices and its tempo take over; a set without readable scenes recalls nothing.
- A first-run factory load starts the set's first scene instead of voices 1 and 2; voices 1 and 2 still start when no set loads.
