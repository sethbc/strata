### Fixed
- A running voice's source switch no longer goes silent when the server's start replies are lost under load: the engine now asks the server which synths run before it forgets a start, and keeps a start it gets no answer about (#1420).
- The engine check now also compares whether each voice runs, so a voice the engine lost while the script shows it running is restarted by the next repair (#1420).
- The engine gate no longer outruns the engine on a device: after a burst of 100 commands it sends 2000 a second, below what the engine handles, so the seven voices switching at once take about a third of a second and lose nothing (#1391).
