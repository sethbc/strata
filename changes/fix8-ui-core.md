### Fixed
- A test now holds a plain K2 on MAIN and FX past the hold time, so the randomize hint can never come to show for a K2 pressed without ALT.
- The test that no encoder or ring edit calls `params:delta` now reads the modal editors under `lib/ui/` too (the zones, scale, slice, voice picker and name entry).
