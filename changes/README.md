# Changelog fragments

Each branch has one fragment, the one its package's brief names:
`changes/<branch-name>.md`, named for the branch, with one or more bullets
under `### Added`, `### Changed` and/or `### Fixed` (omit the headings it does
not use). A package on a new branch adds it; a follow-up package on a branch
that has already landed adds no second one, but extends that branch's
fragment (which may already be on `main`) with its own lines. Write for a
user of the script, one line per change. A line under `### Fixed` states
something a player can notice, or a contributor tool's user (the factory
tool, the device rig, the command-loss reproduction, CI's workflow); work
that changes no behavior (a test, a note, a user page, a comment, unused
code removed) goes under `### Changed` and its line says it changes no
behavior, as `changes/fix7-data-files.md` does.

```
### Added
- Short description of the new behavior.

### Fixed
- Short description of the fix.
```

Work lands in batches (`docs/workflow.md`, Landing in batches): a landing
pull request carries the fragment of each package it lands, each under its
branch's name, and adds none of its own (its branch, `land/batch-<n>`, has
a slash, so it could not name one file here). A pull request that lands no
package, such as a Dependabot pin move (`docs/checks.md`), carries none.

Release process: the release pull request merges the fragments into
CHANGELOG.md under the new version and deletes them. `docs/status.md` changes
only at a release or when a pull request closes an open item, so fragments
never conflict there.

`test/unit/docs_test.lua` checks every tracked entry in changes/ (this file
excepted; `git add` a new fragment before a suite, and an untracked file such
as an editor's swap file is not read): it is one `.md` file, not a folder,
whose name a branch could have (letters, digits, `.`, `_` and `-`, starting
with a letter or digit), with a heading and a bullet under it. A tracked
fragment deleted from the working tree but not yet removed with `git rm` is
skipped, as one being removed (the release deletes the fragments); its name
is still checked. A tree cannot show which branch added a fragment or how
many packages a pull request lands, so those are the review's to check.
