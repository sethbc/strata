### Added
- The device rig traces sclang's socket on a norns (#1391, #1420): every datagram into and out of it captured on the loopback before the socket, its queue and drops, and when sclang read and handled each message, then the engine's record of each voice; its proof accounts for every datagram of a burst that overflows the socket.
