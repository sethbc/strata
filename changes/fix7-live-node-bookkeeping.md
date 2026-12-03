### Fixed
- The engine recovers stale grain readers and other synth records after a lost end notification. A missing start notification keeps a running mix stage or ring writer in place. If both a ring writer and its replacement are missing, the engine restores one writer in order.
- A voice whose filter stays non-finite recovers if the engine misses its first fault report.
