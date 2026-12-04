### Fixed
- A buffer load now reports failure if either channel read cannot be sent, clears any partial audio while the slot still belongs to that load, and preserves a newer load.
