### Fixed
- A quantize test drops a waiting action with its resume posted after a transport reset, so removing the scheduler's "beat moved back" clause (which keeps a dropped action's clock from being canceled then) fails it (#1973).
