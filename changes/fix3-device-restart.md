### Fixed

- The device helper's `restart` restarts JACK with sclang and matron and waits, in its one ssh session, until matron's and sclang's REPLs answer and scsynth is connected to crone, failing after about 90 s naming what is not up (and naming each unit's state when systemctl fails): an SSH logout on a norns removes JACK's shared memory, so a restart of sclang and matron alone left the norns without matron (#1381).
