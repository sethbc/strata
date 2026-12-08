### Changed
- A test now holds a plain K2 on MAIN and FX past the hold time, so the randomize hint can never come to show for a K2 pressed without ALT (no behavior change: the script already did this).
- The test that no encoder or ring edit calls `params:delta` now reads every file under `lib/` (the modal editors and the modules that own encoder rows among them), and catches `params.delta` too (no behavior change).
- Tests now cover the voice presets' file checks: a `voices.data` of a later version or of version 0 is set aside whole, and a stored preset whose type is no key or whose values are not finite numbers is left out with the others kept (no behavior change).
- The UI core's notes match the code: the detent's stop at 0 is a set, the zones editor's learn is a second standing notice, VOICE's ring groups count param rows (the preset row is in none), and MOD randomizes through the shared ALT+K2 (no behavior change).
- The Screen Controls page names FX's ALT+K3 (freeze or release the delay or the reverb under the cursor), says FX's tall dot means the delay or the reverb is frozen, and lists SETUP and IO as the pages with no ALT keys (documentation only, no behavior change).
