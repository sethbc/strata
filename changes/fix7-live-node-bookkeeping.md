### Fixed
- The engine recovers stale grain readers and other synth records after a lost end notification. A missing start notification keeps a running mix stage or ring writer in place.
- A voice whose filter stays non-finite recovers if the engine misses its first fault report.
