### Changed
- The resend of a lost buffer load no longer keeps a recording count it never needed (no behavior change: every recording empties the slot's pending loads first, so the count could never decide), and a test now holds the resend of a load lost together with the recording bound to it, which takes over the load's rollback (#2013, #2041).
- The notes and the contributor rules now say that the engine check's repair of a running voice keeps its held scan and its arc glide and sends both again, as the code has done since #1869 (no behavior change) (#2012).
