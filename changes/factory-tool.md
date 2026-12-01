### Added
- The factory build tool for contributors (`lua tools/factory/lib/factory.lua build` and `verify`): it runs a set's recipe in the real script on the test stubs, writes the set through the script's own save code, and checks that it loads clean on both performance tiers and keeps the factory sets' rules.
