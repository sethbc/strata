### Fixed
- The sync check now refuses every route to the engine through the globals' table (`_G.engine`, an alias of `_G`, `rawget(_G, "engine")`, `package.loaded["_G"]`, `require("core/engine")`), as its notes say, whatever the call's argument count (#2037).
- The docs test for the engine check's defs helper reads the notes' current wording and fails when it finds no helper named, so a retired helper named again fails it (#2038).
- The structure tests' `readData`, `tab.load`, `tab.save`, `clock.cancel` and `util.scandir` rules refuse every spelling of their call, and `docs/checks.md` names the scan rules that still read only some spellings (#2039).
- AGENTS.md's Recordings rule again says only a slot's newest recording's reports act, newest counted per slot, as the record notes say (#2036).
- The command-loss reproduction's sessions start with no first run again, so its tide burst is a first load and its live switches carry no scene tour; its notes mark the 2026-12-07 figures as measured with the first run (#2040).
