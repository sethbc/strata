### Fixed
- After a file was loaded over another and settled, a slot whose later loads were lost no longer saves in buffers.data the file it held before, which the next start would have loaded: it saves the file it holds (#2112).
