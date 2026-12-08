### Fixed
- The sync check now refuses every route to the engine through the globals' table (`_G.engine`, an alias of `_G`, `rawget(_G, "engine")`, `package.loaded["_G"]`, `require("core/engine")`), as its notes say, whatever the call's argument count (#2037).
