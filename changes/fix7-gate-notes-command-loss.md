### Changed
- The engine gate's and engine sync's notes, and the hook registration comments, name every per-voice resend, gate function, mirror record, registry and hook argument the code has, and say that cleanup step 5 cancels the send budget's flush clock (no behavior change) (#1867, #1872, #1873, #1874).

### Fixed
- The command-loss reproduction (`test/command_loss/`) copies the shipped factory sets instead of building them from recipes that no longer exist, so it runs again (#1903).
- The reproduction's sockets now hold norns' 180224 bytes whatever the local SuperCollider asks for (it held twice that under 3.14 and was not capped under 3.13); each run prints the socket's measured size and stops on another (#1866).
- The live command-loss run reports settled only after three answered checks in a row found nothing, and says so when they never came (#1868).
