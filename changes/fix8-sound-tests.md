### Fixed
- A quantize test drops a waiting action with its resume posted after a transport reset, so removing the scheduler's "beat moved back" clause (which keeps a dropped action's clock from being canceled then) fails it (#1973).
- The input level test asserts that a NaN poll value reads 0 on the meter and as the IN source, so removing the guard (with which the meter read NaN and every routing from IN went to full depth) fails it (#1974).
