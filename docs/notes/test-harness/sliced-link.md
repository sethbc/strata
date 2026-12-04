## Must not break

- Start Strata on a future Link bar, and use the observed launch to select the recorded downbeat. Retain both ends of the recording.
- Qualify the independent metronome, both Strata output channels, the applied slice sequence and the two JACK clocks for every scored minute.
- Restore the original instrument, Link clock, empty slot 8 and side files. Retain the original snapshot until recovery verifies it. A retry checks for player edits before it writes any instrument setting.
- Rejudge from the original WAVs and observations. A workstation control or an unqualified take leaves the device check open.

## Record section 12.2

Use the pinned workstation LinkHut and a separate named JACK server as described in [Link setup](link-peer.md). The workstation and norns each need a 48 kHz JACK server, Python 3, a C11 compiler, libjack, `jack_lsp`, `jack_rec` and `timeout`. Preserve the ordinary stereo playback connections from Strata through crone on norns and from LinkHut on the workstation. The tap follows each output's nominal JACK presentation time. It measures the digital playback graph. There is no microphone or acoustic-distance correction.

Begin with Strata idle on its internal clock, with slot 8 empty and zero Link peers. In the shell using the private workstation JACK server, run:

```sh
test/device/rig.sh step link_clock sliced
```

Allow about seven minutes for the four recordings and calibration, plus time to transfer and judge the WAVs. The step checks a disconnected tempo control and exchanges a tempo change in each direction. It loads one known two-second stereo WAV, places eight equal markers and configures the production pattern, note allocator and grain path. It records a minute each of Stretch at 90, 120 and 160 BPM and Repitch at 90. Each pair of 78-second WAVs contains the minute and surrounding clock and audio. The external metronome, known source WAV, both Strata channels and auxiliary timing channels are retained by capture ID. Each endpoint retains its finished recording in its own user state directory until a hash- and size-matched copy reaches the original workstation archive. Closing the controller stops an active recorder. On interruption, retain the original output directory on that workstation. If a killed controller left the global rig lock, verify the recorded workstation and PID and follow the [stale-lock recovery procedure](device-rig.md) before rerunning the step. Recovery retrieves surviving files into the original archive, verifies them and retires the owned copies. If the recorder stopped partway through a take, the rig keeps its partial bytes and records an incomplete outcome.


The source's eight eighth notes have distinct sustained pitches (336, 400, 480, 576, 672, 800, 960 and 1152 Hz), and a 2550 Hz attack and 3310 Hz tail. Voice 1 plays them in order at root 60. The collector reads the actual controls, slot, allocated note, region, transport and reader, and monitors the independent LinkHut throughout each take. Every host and device JACK block contributes a run-specific frame stamp. JACK's 32-bit frame counter advances one block modulo 2³², including through frame zero. Calibration locates its pulse by the same forward distance within the retained second. Block sequence and microsecond timestamps still have to agree across rollover. A separate same-cycle pulse capture checks each auxiliary channel and a timed round trip bounds the clock conversion on both sides of each event. The timing receipt includes the playback latency of the tapped ports, the observed record and playback routes, period and xrun observations.

If instrument restoration fails partway through, Matron records the settings at the interruption. Recovery can resume while those settings still match. A later edit keeps the capture owner and backups in place and the restoration unverified. If Matron restarts and loses the partial readback, recovery can confirm an already restored instrument. A missing terminal receipt after a completed restore requires only verification and receipt publication.

## Read or replay

Each capture writes `12/sliced-link/<id>/final.json`. Its WAV receipts include SHA-256, source ports and take identities. The live run also writes board-attributed per-channel measurements in `audio-measurements.json`. A `.verified.json` receipt records the local WAV size and hash; `.released.json` confirms the endpoint retired its owned copy. After an interrupted operation, `<take>-orphaned-recorders.json` records the recovered files separately from the original failed phases. Rejudge the same rig output with `test/device/rig.sh rejudge 12.2`. A changed WAV, missing recorder, unbracketed launch or uncertain clock leaves the affected measurement pending. A run with incomplete restoration cannot pass.

The first host-clock observation of the running sequencer and the last observation before it started must identify one external bar. The judge follows the measured quarters and their eighth-note midpoints from that bar, for 180, 240, 320 and 180 steps respectively. It checks one attack and one complete tail per step on each channel. It measures the dominant pitch in the middle of each sustain within 5% of the source pitch in Stretch or 0.75 times that pitch in Repitch. The corresponding measured pitches at 90 BPM must also give a Repitch/Stretch ratio between 0.72 and 0.78.

The allowed onset error is ±25 ms and the allowed first-to-last change is ±20 ms. A clock interval wider than 10 ms cannot qualify a step. An error interval inside its limit passes, a disjoint interval fails and an interval crossing the limit stays pending. A partial or unreadable capture stays pending. An arm with a missing or repeated take ID contributes no measurement. A separately identified arm can still establish a failure, including when another capture is unreadable. The verdict names the capture that supplied the measurement. A later interruption, disconnect or restoration failure keeps a clean run pending. A unique take with matching capture ownership, a qualified Link challenge, signed timing and measured audio can still establish a failure. Its take ID identifies the WAV pair and clock observations in the final manifest. The verdict includes the outstanding cleanup alongside the audio fault. The public step rethrows the first acquisition exception and retains later cleanup errors in the manifest. Four qualified stereo takes on the Pi 4 shield are required for the 4.0 result. A factory CM3 capture has its own board-attributed measurement for the deferred compatibility work in #1707.

The disconnected LinkHut must report a finite tempo that differs from the device challenge. Before and after each recorded arm, and throughout its monitored interval, the peer must report a finite tempo within 0.01 BPM of the target. An invalid arm reading leaves that arm unmeasured; other arms can still establish a failure.

## Workstation calibration

The fixture trace and native renderer exercise the real sequencer's commands and deployed SuperCollider definitions. Use a fresh directory for each output. The judge scores the native renders on their original downbeat and retains its per-step measurements:

```sh
python3 test/device/test_sliced_link_fixture.py --traces "$scratch/traces"
python3 -c 'import sys; sys.path.insert(0,"test/device"); import sliced_audio; sliced_audio.write_source(sys.argv[1])' "$scratch/source.wav"
python3 test/device/sliced_link_render.py "$scratch/source.wav" "$scratch/renders" --traces "$scratch/traces"
python3 test/device/sliced_audio.py "$scratch/renders" "$scratch/measurements.json"
```

The native controls omit a hit, repeat a hit at the same pitch, change a slice ID, shorten the tail, delay the score a full bar or play Stretch in the Repitch arm. A native unmodified render can also produce a late onset or a shifted dominant peak. Read the measurements against the original clock and source. The final section 12.2 result requires the physical paired recordings.
