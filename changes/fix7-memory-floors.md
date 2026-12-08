### Changed
- The memory check's mixed floors now confirm, by node ID in the allocation census, every live, fading and cutting voice and grain synth they claim, and on high every spectral writer, so a lighter workload can no longer pass a floor (a test change, no behavior change) (#1839).
- The memory check now measures a spectral writer's share of the real-time pool against a limit of its own, 88 KB (a test change, no behavior change) (#1843).

### Fixed
- The high tier's memory step-down now counts every buffer the engine allocates (the spectral writers' FFT buffers, the tuning table and the peak buffers, 130 kB more), and the performance check sums them all (#1841).
