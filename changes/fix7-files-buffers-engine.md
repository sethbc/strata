### Fixed
- A memory folder (`/dev/shm`) that another program fills after Strata starts now fails at most one save or slice analysis: the following ones keep their temporary files on the norns' storage and succeed, until a new measurement a minute later finds room there again (#1827).
