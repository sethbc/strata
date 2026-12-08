### Fixed
- After a file was loaded over another and settled, a slot whose later loads were lost no longer saves in buffers.data the file it held before, which the next start would have loaded: it saves the file it holds (#2112).
- A take stopped with K3 whose ended report came late no longer leaves the slot empty in buffers.data until the take's length arrives: a quit in that moment keeps the file or take the slot held before (#2107).
