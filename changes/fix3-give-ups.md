### Fixed
- A recording started while the server is still busy with a long file job no longer comes out silent: it waits for its slot to be cleared before it starts (#1369).
- A longer recording into a slot that already holds audio no longer shows the old waveform stretched over the new length when the engine misses a reply from the server (#1370).
- The engine notes give the longest wait for a file job on each tier: up to 305 s with 300 s slots on high, not 21 s (#1371).
