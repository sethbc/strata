### Fixed
- The scene overwrite confirmation time is kept when a factory set loads, or a PSET saved before the setting existed; a factory set's line for it is refused (#1291).
- A PSET whose damaged side file could not be moved aside saves its side files again once that file is removed from the card, without loading the PSET again (#1292).
- A factory set whose sample is there but cannot be opened stops loading and is tried again next time, as for a sample that cannot be read, instead of being reported missing and marked loaded (#1303).
- A PSET with Windows (CRLF) line endings loads its buffer files again, by their paths without the line's carriage return (#1304).
