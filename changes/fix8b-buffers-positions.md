### Changed
- The resend of a lost buffer load no longer keeps a recording count it never needed: a recording sent after the load already leaves nothing to take over, and a test now holds that case (#2013).
- The notes and the contributor rules now say that the engine check's repair of a running voice keeps its held scan and its arc glide and sends both again, as the code has done since #1869 (#2012).
