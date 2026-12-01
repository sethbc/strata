### Fixed
- The engine check measures the delay's real-time memory over 128 nodes, in steps of about 0.13 KB, so a reading one 0.84 KB probe step high no longer fails it with nothing changed (#1294).
- A delay time swept across the edge of a Clear's refill (by an LFO, a macro or a turned knob) no longer clicks: the delay's return and feedback fade out whenever the moving tap closes and open again only from silence (#1310).
- The engine check's delay area lengthens the delay time inside a Clear's refill window, the case 3.9.0 replayed discarded audio in, and requires the discarded tone to stay silent (#1311).
- The engine notes and status give the delay's, the reverbs' and Karplus's real-time memory as the memory check reads them now, older figures labeled with their release (#1295).
