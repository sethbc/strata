### Changed
- The tests of a MIDI key let go under latch while the morph moves now move the morph's y axis and diagonally on a four-scene pad, so a break of the carry's y arithmetic fails a test (#2137). No behavior changes: the carry was already right on both axes.
- The command-loss notes now say at which commit and how their stub burst counts were counted; recounted three times each on the stubs, every figure stood (#2144). No behavior changes.
