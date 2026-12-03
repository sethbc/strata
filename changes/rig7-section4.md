### Fixed
- The freeze rig checks for audible sound in the FFT frames of every pitch window before passing a hold.
- The freeze rig checks that its buzz calibration finds the injected 40 Hz line.
- The filter rig requires three reverb tails with audible FFT frames across each tail and a matching full-length calibration recording.
- The loop rig requires enough short grains in each direction, and the quantize rig counts only recordings that supply grains.
