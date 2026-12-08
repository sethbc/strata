# Changelog fragments

Each package adds one fragment, the one its brief names:
`changes/<branch-name>.md`, named for the package's own branch, with one or
more bullets under `### Added`, `### Changed` and/or `### Fixed` (omit the
headings it does not use). Write for a user of the script, one line per change.

```
### Added
- Short description of the new behavior.

### Fixed
- Short description of the fix.
```

Work lands in batches (`docs/workflow.md`, Landing in batches): a landing
pull request carries the fragment of each package it lands, each under its
package's name, and adds none of its own (its branch, `land/batch-<n>`, has
a slash, so it could not name one file here). A pull request that lands no
package, such as a Dependabot pin move (`docs/checks.md`), carries none.

Release process: the release pull request merges the fragments into
CHANGELOG.md under the new version and deletes them. `docs/status.md` changes
only at a release or when a pull request closes an open item, so fragments
never conflict there.

`test/unit/docs_test.lua` checks every entry in changes/ (this file excepted):
it is one `.md` file, not a folder, whose name a branch could have (letters,
digits, `.`, `_` and `-`, starting with a letter or digit), with a heading and
a bullet under it. A tree cannot show which branch added a fragment or how
many packages a pull request lands, so those are the review's to check.
