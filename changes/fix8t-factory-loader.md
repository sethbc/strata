### Fixed
- A first run refused because your scenes file could not be read or used stays refused at every later start, even when Strata could not write down the refusal: the copy of that file kept aside as `scenes.data.kept` counts as your scenes, so the first-run set never replaces your sound at the next start; SETUP's factory sets list still loads it by hand (#2079).
