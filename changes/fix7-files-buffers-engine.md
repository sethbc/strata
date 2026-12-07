### Fixed
- A memory folder (`/dev/shm`) that another program fills after Strata starts now fails at most one save or slice analysis: the following ones keep their temporary files on the norns' storage and succeed, until a new measurement a minute later finds room there again (#1827).
- Saving a buffer longer than 16 s, or ending a recording that long, no longer delays commands, hits and LFO sends while its two temporary files are deleted: a separate process deletes them, as a long slice analysis already did (#1828).
