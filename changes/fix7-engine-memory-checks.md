### Fixed
- The engine memory check detects lost probe commands, and the memory and window checks verify group cleanup before reusing their buses.
- A fixed-size memory measurement now identifies missing nodes before reporting a figure and verifies that cleanup emptied its group.
- The idle FDN comparison now verifies its calibration and measured reverb before accepting the pool figure.
- The memory and FDN checks confirm the cut holds and RT60 resources have been released before taking the next measurement.
