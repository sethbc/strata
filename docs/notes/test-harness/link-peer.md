## Must not break

- All device Link modes check for stopped voices, patterns and tour and a finished scene fade. A busy instrument keeps playing through a refused attempt.
- A join needs measurements from both independent endpoints and a disconnected control.
- The workstation control reads actual JACK output. Device capture restores the clock and slot and saves its own evidence.
- A workstation metronome recording covers the external reference only. The sliced Strata output remains a device measurement.

## A workstation Ableton Link peer

The device rig uses Ableton's unmodified JACK `LinkHut` executable from the Link
revision selected by norns. Each instance is a real Link participant with a
separate process and JACK output ports. On a workstation with a C++ compiler,
CMake, JACK development headers, libatomic and a norns checkout, build in a
fresh scratch directory. These commands leave the norns checkout untouched.

```sh
norns_src=~/src/norns
scratch=$(mktemp -d)
link_pin=$(git -C "$norns_src" rev-parse HEAD:third-party/link)
git clone --no-checkout https://github.com/Ableton/link.git "$scratch/link"
git -C "$scratch/link" checkout --detach "$link_pin"
git -C "$scratch/link" submodule update --init
cmake -S "$scratch/link" -B "$scratch/build" -DCMAKE_POLICY_VERSION_MINIMUM=3.5 \
  -DLINK_BUILD_JACK=ON -DCMAKE_BUILD_TYPE=Release
cmake --build "$scratch/build" --target LinkHut -j2
export STRATA_LINK_HUT="$scratch/build/bin/LinkHut"
sha256sum "$STRATA_LINK_HUT"
```

At norns `227aa044` this builds Link `adbbb529` with Asio `01b4e87c`.
An isolated workstation control needs a private network and a running JACK
server with two playback ports. Start the following inside that network with
the norns and other Link equipment disconnected. A dummy JACK server is
sufficient. `jack_rec` and `jack_lsp` must be on PATH.

```sh
python3 test/device/link_peer.py "$STRATA_LINK_HUT" "$scratch/workstation-proof"
```

The control records one output port from each process into the left and right
channels of a 48 kHz JACK WAV at a 48 kHz server rate. A start while disconnected
gives clicks only from the leader. Once the two clients join, each sees exactly
one peer. Changing the follower's quantum to three leaves the leader at four.
The control restores four, starts transport and records one minute each at
90, 120 and 160 BPM. It checks corresponding clicks within 10 ms and successive
beat periods and accumulated drift within 20 ms. Its WAV measurements distinguish the 1568 Hz downbeat from the 1109 Hz quarters and require an accent every four beats. Both channels must go silent on stop, and each peer
must report zero after disconnect. The WAVs and `observations.jsonl` remain in
the new output directory. `--seconds 8` runs a shorter setup check.

## Device run

Use the allocated hardware slot. Start a workstation JACK server on the same
machine that runs the rig, with two playback ports and no other LinkHut client.
The workstation and norns must share a network permitting Link multicast. LinkHut discovers active interfaces automatically.
Start with norns on its internal clock and keep other Link clients off that
network for the duration. Stop all voices, patterns and the scene tour, and let any
fade finish before starting. Use an empty slot 8 for the recording trial. The
reference trial checks for `jack_rec` and the workstation peer’s output port
before switching the instrument to Link.

```sh
# In a subshell so the named JACK server is private to this run.
export JACK_DEFAULT_SERVER=strata-link-slot-$$ JACK_NO_START_SERVER=1
jackd -r -n "$JACK_DEFAULT_SERVER" -d dummy -r 48000 -p 256 >"$scratch/jack.log" 2>&1 &
jackpid=$!
trap 'kill "$jackpid"; wait "$jackpid" || true' EXIT
sleep 1
jack_lsp
test/device/rig.sh step link_clock peer
test/device/rig.sh step link_clock record
test/device/rig.sh step link_clock reference
```

The first command changes the norns tempo while the workstation is detached.
It then joins them, repeats the same randomized norns tempo, changes the tempo
by one BPM from the workstation and reads the return change at matron.
The JSON includes the clock source, peer count, tempo, beat and quantum at
both endpoints. Both must return to zero peers. The rig restores the previous
clock parameters and closes its own JACK client on exit. The rig disables
matron's Link transport following while measuring, so the metronome can start
without starting Strata's sequencer.

The recording trial takes the existing 8.3 displaced-marker, beat and bar
WAVs with Link as matron's clock. It uses the same sample-offset and clock-wake
checks as the internal-clock trial. Run `step record_timing sync` for the
separate internal measurement. The reference trial follows norns through
90, 120 and 160 BPM and records one minute of the workstation metronome at each
tempo. Each run writes a new `link/<capture>/capture.json` and its WAVs with
the current device build, hardware identity and hash of the workstation binary.
The separate `step link_clock sliced` records the simultaneous Strata output, the external metronome and the 90 BPM Repitch control for section 12.2. Its qualification and replay procedure are in [Sliced Link recording](sliced-link.md).
