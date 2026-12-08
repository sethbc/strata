### Changed
- A test now pins what a revived armed replace take's crossing does to its slot: emptied, on no path and unbound (no behavior change) (#1884).
- Tests now fail when any of eight recorder guards is removed, and a repeated K3 during a dub's fallback is pressed partway through it (no behavior change) (#1885).
- The recorder drops four checks no input could reach; the notes name the rules they repeated (no behavior change) (#1886).
- Recording tests reach a slot's length and rate through the reports and file headers that produce them, never by setting them (no behavior change) (#1887).
- The recorder's notes, AGENTS.md and code comment state that a displaced take's terminal still acts, through `displaced_take_terminal` (no behavior change) (#1882).
- The recorder's description of its retained take and of `state().previous` match the code since #1647 and #1692 (no behavior change) (#1883).
