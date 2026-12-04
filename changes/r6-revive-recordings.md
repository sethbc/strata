### Fixed

- A recovered take uses its own sample rate and scratch-save outcome, so the next overdub stays playable (#1568).
- A late armed receipt restores the waiting recording and its K3 stop action (#1569).
- Arming a recovered replace take keeps the prior audio eligible for cancellation, honors a failed scratch write, and unbinds the prior sample when the engine empties the slot (#1643, #1644, #1645).
- A restored armed recording follows the engine's confirmed slot length regardless of whether its arm or length report arrives first (#1646).
- A superseded armed recording can no longer revive itself over a subsequent file or clear (#1647).
- A recovered replace take shows the latest slot length and matching sample binding as soon as it arms (#1648).
