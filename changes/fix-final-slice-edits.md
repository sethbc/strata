### Fixed
- A slice cut stored within 10 ms of the audio's end (from 3.9.0, or made on a longer load) no longer makes every other add, delete and nudge of the file's cuts fail with `too close`; it stays and plays until it is deleted or the slices are remade.
- A nudge never moves a slice cut against the way it was turned: a cut stored in the last 10 ms no longer jumps back when nudged toward the end, and a nudge with no room that way moves nothing and the hint row says `too close`.
- Slice cuts stored closer than 10 ms to each other (a `samples.data` written elsewhere, or a file replaced by one at a higher sample rate) no longer make every other edit of the file's cuts fail with `too close`; they stay and play.
