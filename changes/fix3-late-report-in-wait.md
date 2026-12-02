### Fixed
- A recording that the engine starts late now runs its full length from its real start: while the script waits for a recording that has already run out its time, or after it has given up and shown the buffer empty, a late start shows the buffer recording again until the recording ends, instead of empty, or as a finished take before it is written (#1395).
