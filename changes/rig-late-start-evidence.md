### Fixed
- Require device evidence of the zero-report start, scan progress and one-shot exhaustion before the rig passes the late-load check (#1450, #1451).
- Check late-start timing from the observed start, verify the held control and recorded frequencies, and restore the rig if console or evidence setup is interrupted (#1470 to #1474, #1479).
- Reject intermittent audio in the late-start rig's held control using short windows from its first sample through its tail (#1471).
