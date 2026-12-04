### Fixed

- Offline replay preserves the cited post-reload crash finding when its soak is missing and identifies the missing evidence (#1618).
- A soak now fingerprints its raw samples. Replay selects that capture or a uniquely identified historical run, including archived samples after an interrupted rerun (#1614).
- An incomplete soak names its missing sample data and leaves other requested rows eligible for replay (#1613).
- Gate replay names the diagnostics selected for its commit, including archived files (#1615).
- A partial transient timing capture retains its filename, so a corrected capture can be replayed. Historical automatic pending rows can be recovered too (#1616).
