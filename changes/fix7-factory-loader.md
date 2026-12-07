### Changed
- A factory set load keeps your action quantize (SEQ's `quantize` row) and scrub friction (BUFFER's `fric`), as it keeps the rest of your rig; the shipped sets no longer carry either (#1910).

### Fixed
- A first-run set load that fails partway (a sample that cannot be copied, the scenes that cannot be backed up, an error) is no longer tried again at the next start, where it would have replaced the sound and scenes you made in between (#1916).
- A factory set load that stops partway now says so on the hint row: `set not loaded` when a sample cannot be copied, `set partly loaded` when an error stops it after some of the set is in place, `set loaded` when one stops it only as it finishes, with the whole set in place; the factory sets page says what each leaves (#1900).
- Loading tide while the scene sequencer already runs starts tide's tour fresh from its first scene at its own pace, instead of finishing the old hold and skipping its next scenes (#1909).
