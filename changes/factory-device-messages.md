### Added

- A test pins device.sh mirror's refusal of an unsafe source: empty, `/`, a colon, not a folder (#1324).

### Fixed

- device.sh restore says the connection failed when its removal's ssh drops, instead of blaming a late file, and its earlier-day refusal names both steps, `--kept <date>` then `--yes` (#1323).
