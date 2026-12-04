### Fixed

- The late-reader check keeps faults from a readable console when its sibling listener fails to stop. The live result and replay report the recorded fault, and a clean interrupted run stays pending (#1752).
