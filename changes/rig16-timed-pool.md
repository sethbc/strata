### Fixed

- The reverb rig takes its 20 CPU readings on the device clock and identifies late samples, process changes and other xrun-counter readers. It retains measured xruns from incomplete windows and withholds pair statistics when the workload or freeze failed verification.
- The Pi 4 allocation check observes one engine tree after both source groups resume. Its result records the source-switch times, the group acknowledgements and the raw running tree. Recovery is retained until the observer finishes and the final release is acknowledged.
