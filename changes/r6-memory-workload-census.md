### Fixed
- The engine memory check verifies all 21 live, fading and cutting buffer-grain synths when it measures the all-buffer floor on either tier (#1562).
- The single-recording memory floors now require the chosen slot’s recorder to start and remain present at the measurement (#1563).
- The server takes its workload census after allocating the memory probes so the tree reply cannot displace a probe (#1622).
- The memory census uses anonymous allocation probes so their start notifications cannot crowd out its workload report (#1637).
