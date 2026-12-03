### Fixed
- A running voice's source switch no longer goes silent when the server's start replies are lost under load: the engine now asks the server which synths run before it forgets a start, and keeps a start it gets no answer about (#1420).
- The engine check now also compares whether each voice runs, so a voice the engine lost while the script shows it running is restarted by the next repair (#1420).
- The engine gate no longer outruns the engine on a device: after a burst of 100 commands it sends 2000 a second, under sclang's ordinary rate, so the seven voices switching at once take about a third of a second; a step played just behind a seven-voice recall can land up to 0.3 s late (0.12 s before) (#1391).
- A step's notes no longer wait behind continuous traffic: fades, LFOs, the arpeggiator and MPE expression together stay within what the gate refills less a reserve for steps, so a long fade with MPE moves its values more coarsely instead of delaying the beat (#1391).
