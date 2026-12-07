// StrataMix.sc
// The mix area: one persistent mix stage per voice (\strataVoiceMix), which
// holds what all of a voice's grain synths share: the voice filter
// (voiceFilter), the voice-level gain (voiceLevel), its dry level and its
// delay and reverb sends (voiceOutput: 3.8's plain sends), the mirror and
// the voice tap. Holds the voices' path buses and mix groups, the send
// buses and their filtered copies. See docs/notes/engine/mix.md.

+ Engine_Strata {
    // The mix area (order 120)
    strataAreaMix {
        ^(
            order: 120,
            allocState: { this.areaCall(\allocMixBuses) },
            addDefs: { this.areaCall(\addVoiceMixDef); [\strataVoiceMix] },
            start: { this.areaCall(\startVoiceMixes) },
            stop: { this.areaCall(\stopVoiceMixes) },
            free: { this.areaCall(\freeMixBuses) },
            effectKeys: numVoices.collect({ arg voice; this.voiceMixKey(voice) }),
            // The stage's own grain params: kept with the voice's other grain
            // controls (so a replaced stage restarts with them), then sent
            // to the stage, never to a grain synth
            grainParamHandlers: (
                filterType: { arg voice, value; this.setStageParam(voice, \filterType, value) },
                filterFreq: { arg voice, value; this.setStageParam(voice, \filterFreq, value) },
                filterRes: { arg voice, value; this.setStageParam(voice, \filterRes, value) },
                filterMix: { arg voice, value; this.setStageParam(voice, \filterMix, value) },
                dry: { arg voice, value; this.setStageDry(voice, value) },
                delaySend: { arg voice, value; this.setStageParam(voice, \delaySend, value) },
                reverbSend: { arg voice, value; this.setStageParam(voice, \reverbSend, value) }
            )
        )
    }

    // A stage's persistent key (one of effectKeys)
    voiceMixKey { arg voice; ^("voiceMix" ++ voice).asSymbol }

    // A voice's mix group (areaState[\mix][\mixGroups]): buffer and input
    // grain synths at its head, the stage at its tail, just before the
    // voice's mod synth in processGroup
    voiceMixGroup { arg voice; ^areaState[\mix][\mixGroups][voice] }

    // The bus a grain synth of this source writes: the synth path for the
    // voice's own synth (source 0), the other path for a slot or the input
    voicePathBus { arg voice, source;
        ^if (source == 0) { areaState[\mix][\synthPaths][voice] } { areaState[\mix][\otherPaths][voice] }
    }

    // The voice-level gain: amp, the amplitude crossmod and the accent. The
    // one place this level is computed: the stage applies it on the other
    // path, every voice SynthDef to its own output (voiceModulation,
    // StrataVoiceDefs.sc); 3.4's offsets change only its callers
    voiceLevel { arg amp, modSig, accent;
        ^(amp * (1 + modSig) * (1 + accent)).clip(0, 2)
    }

    // Keep the value with the voice's grain controls and set it on the stage
    setStageParam { arg voice, param, value;
        grainControls[voice][param] = value;
        this.setSynth(this.voiceMixKey(voice), param, value);
        ^true
    }

    // A dry edit while the voice sounds (voiceSounding: its release tail
    // included) moves the target, which the stage follows over fxMixLag
    // (dryFading 1). One while it is silent (before its first start, or
    // once every synth of it has ended) sets the baseline and the target
    // in one server command with dryFading 0, so the next sound starts at
    // that level from its first sample (#1729, #1835): start_voice sends
    // the dry level just before voiceOn.
    setStageDry { arg voice, value;
        grainControls[voice][\dry] = value;
        if (this.voiceSounding(voice)) {
            this.setSynth(this.voiceMixKey(voice), \dry, value, \dryFading, 1);
        } {
            this.setSynth(this.voiceMixKey(voice), \dry, value, \initialDry, value.clip(0, 1), \dryFading, 0);
        };
        ^true
    }

    // Whether anything of the voice can still reach its stage: its voice or
    // grain synth running or releasing, a synth a switch is fading or
    // cutting, or an extra note's synth (live, releasing or cutting). The
    // mod synth writes no audio path. sclang forgets a synth at its /n_end,
    // so a voice it calls silent has nothing left on the server
    voiceSounding { arg voice;
        var releasing = releasingSynths[voice];
        ^this.voiceRunning(voice)
            or: { releasing[this.voiceKey(voice)].notNil } or: { releasing[this.grainKey(voice)].notNil }
            or: { fadingSynths[voice].notEmpty } or: { cuttingSynths[voice].notEmpty }
            or: { areaState[\notes][\slots][voice].copyToEnd(1).any({ arg record;
                record[\synth].notNil or: { record[\cutting].notNil } }) }
    }

    // The lag (s) of every send, dry level and return level (and of a lifted
    // node's input fade, liftFade): 3.0's delay lagged its mix by as much
    fxMixLag { ^0.05 }

    // The buses (areaState[\mix]): the delay and reverb sends (stereo audio,
    // written by every stage) and their copies after the master filter
    // (...Post). The effects area's buses are
    // named here too: dry (mainBus, every stage's out), dryPost
    // (filterBus), delayReturn (delayBus) and reverbReturn (reverbBus). Each
    // voice has its two paths (stereo audio): the synth path (synthPaths,
    // written by its synth-source grain synths) and the other path
    // (otherPaths, its buffer and input grain synths), and its mix group
    // (mixGroups, created in start). stageControls holds, per voice, the
    // Dictionary a stage starts with: its buses and silent mod slots (never
    // SynthDef defaults, which are the buses of the last engine built);
    // tapOut is added in start, once the record area has allocated the taps.
    allocMixBuses {
        var state = areaState[\mix], server = context.server;
        [\delaySend, \reverbSend, \delaySendPost, \reverbSendPost].do({ arg name; state[name] = Bus.audio(server, 2) });
        state[\dry] = mainBus;
        state[\dryPost] = filterBus;
        state[\delayReturn] = delayBus;
        state[\reverbReturn] = reverbBus;
        state[\synthPaths] = Array.fill(numVoices, { Bus.audio(server, 2) });
        state[\otherPaths] = Array.fill(numVoices, { Bus.audio(server, 2) });
        state[\mixGroups] = Array.newClear(numVoices);
        state[\replacing] = Array.fill(numVoices, false);
        state[\stageControls] = Array.fill(numVoices, { arg voice;
            var controls = Dictionary[
                \voice -> voice, \synthIn -> state[\synthPaths][voice].index, \otherIn -> state[\otherPaths][voice].index,
                \out -> mainBus.index, \mirrorOut -> granBuses[voice].index,
                \modBus1 -> silentBus.index, \modBus2 -> silentBus.index, \modBus3 -> silentBus.index
            ];
            controls.putAll(this.mixBusControls);
            controls
        });
    }

    // A mix bus by name (areaState[\mix])
    mixBus { arg name;
        ^areaState[\mix][name]
    }

    // A stage's bus controls (voiceOutput's named controls) for this
    // engine's buses
    mixBusControls {
        ^Dictionary[
            \delaySendOut -> this.mixBus(\delaySend).index,
            \reverbSendOut -> this.mixBus(\reverbSend).index
        ]
    }

    // The mix area's own buses (every node is gone by now)
    freeMixBuses {
        var state = areaState[\mix];
        [\delaySend, \reverbSend, \delaySendPost, \reverbSendPost].do({ arg name; this.mixBus(name).free });
        (state[\synthPaths] ++ state[\otherPaths]).do({ arg bus; bus.free });
    }

    // The voice's stage. Persistent (started in the mix area's start, freed
    // in its stop, an effectKey): what its grain synths play is filtered
    // once, on two paths (the synth path needs no level, a voice synth
    // already applied amp, crossmod and accent; the other path takes the
    // voice-level gain after its filter, so a moving gain is not smeared
    // through the filter's memory). The two inputs and the two filtered
    // pairs go through zeroBadValues (a NaN from one grain synth, or a
    // filter gone bad, never reaches the buses); a stage whose filter goes
    // bad (its raw outputs read NaN or inf: codes 1 and 2 of
    // CheckBadValues, never code 3, a denormal) is replaced in place
    // (replaceBadVoiceMix). The mirror is the other path only, filtered and
    // after the level; the tap the whole output, before the dry level and the
    // sends (so a voice at dry 0 still records and feeds its readers).
    // voiceMixMod (the modulation area's, StrataModulation.sc) declares the
    // stage's fastModIn, gate and mute controls and gives the level lines
    // their amp offset and gate.
    addVoiceMixDef {
        SynthDef(\strataVoiceMix, {
            arg synthIn, otherIn, out, mirrorOut, amp=1, modBus1=0, modBus2=0, modBus3=0,
            modAmpAmt1=0, modAmpAmt2=0, modAmpAmt3=0, t_trig=0, velocity=1,
            filterType=0, filterFreq=5000, filterRes=0.5, filterMix=0, dry=1, delaySend=1, reverbSend=1;
            var voice = \voice.kr(0);
            var c = this.voiceMixMod((
                synthIn: synthIn, otherIn: otherIn, out: out, mirrorOut: mirrorOut,
                tapOut: \tapOut.kr(areaState[\record][\tapSink].index),
                amp: amp, modBuses: [modBus1, modBus2, modBus3], modAmpAmts: [modAmpAmt1, modAmpAmt2, modAmpAmt3],
                t_trig: t_trig, velocity: velocity, filterType: filterType, filterFreq: filterFreq, filterRes: filterRes,
                filterMix: filterMix, dry: dry, delaySend: delaySend, reverbSend: reverbSend
            ));
            var guard = { arg signal; signal.collect({ arg channel; this.zeroBadValues(channel) }) };
            var synthPath = guard.(In.ar(c[\synthIn], 2)), otherPath = guard.(In.ar(c[\otherIn], 2));
            // one set of lagged controls on four channels: two filter banks
            var raw = this.voiceFilter(synthPath ++ otherPath, c[\filterType], c[\filterFreq], c[\filterRes], c[\filterMix]);
            var codes = raw.collect({ arg channel; CheckBadValues.ar(channel, 0, 0) });
            var bad = InRange.ar(codes, 1, 2).sum > 0;
            var filtered = guard.(raw);
            var modSig = this.crossmodAmp(c[\modBuses].collect({ arg bus; In.kr(bus, 1) }), c[\modAmpAmts]);
            var accent = this.voiceAccent(c[\t_trig], c[\velocity]);
            // (3.4's amp offset on both paths, and its gate and mute on the
            // whole output but the mirror: voiceMixMod's ampOffset 0 and
            // voiceGate 1 fold both lines to 3.3's)
            var other = filtered.drop(2) * this.voiceLevel(c[\amp], modSig + c[\ampOffset], accent);
            var sig = ((filtered.keep(2) * this.voiceLevel(1, c[\ampOffset], 0)) + other) * c[\voiceGate];
            // Report the first bad sample and retry once a second while it
            // persists, even when the first notification was lost (#1493).
            SendReply.ar(Trig1.ar(bad, SampleDur.ir) + (bad * Impulse.ar(this.mixBadRetryHz)), '/strataVoiceMixBad', voice);
            this.voiceOutput(sig, c[\out], c[\dry], c[\delaySend], c[\reverbSend]);
            Out.ar(c[\mirrorOut], other);
            Out.ar(c[\tapOut], sig);
        }).add;
    }

    mixBadRetryHz { ^1 }

    // The seven mix groups, at the tail of processGroup in voice order (the
    // first mod synth moves its group next to it), a stage at each group's
    // tail, the voice's tap on its stageControls, and the responder that
    // replaces a stage whose filter went bad
    startVoiceMixes {
        var state = areaState[\mix];
        numVoices.do({ arg voice;
            state[\stageControls][voice][\tapOut] = areaState[\record][\voiceTaps][voice].index;
            // the group and its stage in one bundle (#1386: startPersistent)
            this.areaCall(\startPersistent, {
                state[\mixGroups][voice] = Group.tail(processGroup);
                synths[this.voiceMixKey(voice)] = Synth(\strataVoiceMix, this.voiceMixArgs(voice),
                    state[\mixGroups][voice], \addToTail);
            });
        });
        state[\badResponder] = OSCFunc({ arg msg; this.areaCall(\replaceBadVoiceMix, msg[1], msg[3].asInteger) },
            '/strataVoiceMixBad', context.server.addr);
    }

    // A stage's start controls: its buses and silent mod slots, then the
    // voice's kept values (amp, crossmod routing and amounts, filter, sends)
    voiceMixArgs { arg voice;
        ^areaState[\mix][\stageControls][voice].asKeyValuePairs
            ++ this.controlPairs(\strataVoiceMix, voiceControls[voice])
            ++ this.controlPairs(\strataVoiceMix, grainControls[voice])
            ++ [\initialDry, (grainControls[voice][\dry] ? 1).clip(0, 1)]
    }

    // Replace a stage whose filter went bad, in place (one server step, the
    // same group and key), from its start controls and the voice's kept
    // values. nodeID is the stage that sent the reply: a reply from a node
    // already replaced, or from another engine on this server, does
    // nothing, and at most one replacement per voice is in flight.
    replaceBadVoiceMix { arg nodeID, voice;
        var state = areaState[\mix], key, old, replacement;
        if (this.validVoice(voice)) {
            key = this.voiceMixKey(voice);
            old = synths[key];
            if (old.notNil and: { old.nodeID == nodeID } and: { state[\replacing][voice].not }) {
                state[\replacing][voice] = true;
                replacement = Synth.replace(old, \strataVoiceMix, this.voiceMixArgs(voice));
                synths[key] = replacement;
                this.watchVoiceMix(voice, [old], replacement);
                ("strata: voice " ++ (voice + 1) ++ " mix stage reset (bad values)").postln;
            };
        };
    }

    // A stage's replacement is in flight until its /n_go, which clears the
    // voice's replacing flag. One whose /s_new failed (no room in the
    // real-time pool) sends none (#886): past startConfirmWait, as the
    // start confirmation waits (watchStart), judge it on the next ordered
    // tree. Only a missing replacement needs restartVoiceMix. stale holds
    // its predecessor, freed when the replacement is proved missing.
    watchVoiceMix { arg voice, stale, replacement;
        var state = areaState[\mix];
        var key = this.voiceMixKey(voice);
        var confirmed = OSCFunc({ if (synths[key] === replacement) { state[\replacing][voice] = false } }, '/n_go', context.server.addr,
            argTemplate: [replacement.nodeID]).oneShot;
        SystemClock.sched(this.startConfirmWait, {
            confirmed.free;
            if (this.pastStop.not and: { state[\replacing][voice] } and: { synths[key] === replacement }) {
                this.areaCall(\judgeRoleStart, key, { arg ids;
                    if (synths[key] === replacement) {
                        if (ids.includes(replacement.nodeID)) { state[\replacing][voice] = false } {
                            this.areaCall(\restartVoiceMix, voice, stale, replacement);
                        };
                    };
                });
            };
            nil
        });
    }

    // A replacement that never started (watchVoiceMix): while it is still
    // the voice's stage, unconfirmed, and the engine is not past stop
    // (pastStop), the stage it replaced and the replacement itself are
    // freed, quietly (either may be gone or never have run), and a stage
    // starts again at the tail of the voice's mix group, from its start
    // controls and the voice's kept values, watched the same way
    restartVoiceMix { arg voice, stale, replacement;
        var state = areaState[\mix], key = this.voiceMixKey(voice), restarted;
        if (this.pastStop or: { state[\replacing][voice].not } or: { synths[key] !== replacement }) { ^this };
        context.server.makeBundle(nil, {
            this.sendToSynth(*(stale ++ [replacement]).collect({ arg node; node.freeMsg }));
            restarted = Synth(\strataVoiceMix, this.voiceMixArgs(voice), state[\mixGroups][voice], \addToTail);
        });
        synths[key] = restarted;
        this.watchVoiceMix(voice, [], restarted);
        ("strata: voice " ++ (voice + 1) ++ " mix stage started again (its replacement never started)").postln;
    }

    // The stages, then their groups (quietly, as every node is freed here)
    stopVoiceMixes {
        var state = areaState[\mix];
        state[\badResponder] !? { arg responder; responder.free };
        numVoices.do({ arg voice;
            var synth = synths.removeAt(this.voiceMixKey(voice));
            if (synth.notNil) { this.sendToSynth(synth.freeMsg); synth.free(false) };
        });
        state[\mixGroups].do({ arg group; group !? { group.free } });
    }

    // A signal's stereo output through the voice's own filter: the
    // master filter's design (multimodeFilter: the three types weighted by
    // a lagged type match, so a type change crossfades over 20 ms; the
    // cutoff rises at most cutoffRiseRate), with the cutoff and mix lagged
    // 0.05 s as the master's. filterMix 0 (the default) passes sig unchanged.
    // filterType is only rounded (Lua sends 0-2; any other value leaves the
    // filter out), one UGen less in every stage than the master's clip.
    voiceFilter { arg sig, filterType, filterFreq, filterRes, filterMix;
        ^this.multimodeFilter(sig, filterFreq.lag(0.05).clip(20, 20000), filterRes.clip(0, 1), filterType.round,
            filterMix.lag(0.05).clip(0, 1))
    }

    // Write a stage's stereo output: plain sends (3.8). The dry bus takes
    // the signal times the voice's dry level, each send bus the signal times
    // its send (each 0-1, lagged fxMixLag); the sends are taken before the
    // dry level, so a voice at dry 0 is fully wet. The returns are levels of
    // their own (the delay's and the reverb's mix), and the master sums the
    // three (masterSum, StrataEffects.sc). (The stage writes the mirror and
    // the tap itself, before the dry level.)
    voiceOutput { arg sig, out, dry, delaySend, reverbSend;
        // An unmapped audio control takes its scalar /n_set value at the
        // first sample of the block. While dryFading is 0 (setStageDry on
        // a silent voice) the gain is the baseline alone, from the block's
        // first sample, and the lag passes its input (the difference, 0),
        // so it holds no stale state. From the first dry edit while the
        // voice sounds (dryFading 1) the difference from the baseline
        // follows the 50 ms lag, starting from 0 (#1729, #1835). The
        // default, 1, keeps a dry level set alone following it as before
        // (a replacement stage starts with its baseline at its dry, so
        // the difference is 0 either way).
        var initial = \initialDry.ar(1), fading = \dryFading.ar(1);
        // (the lag's time reads the audio control's first sample, as
        // A2K would: a control-rate Lag takes an input's first sample)
        var difference = (dry.clip(0, 1) - A2K.kr(initial)).lag(this.fxMixLag * fading);
        var dryGain = initial + (difference * fading);
        Out.ar(out, sig * dryGain);
        Out.ar(\delaySendOut.kr(this.mixBus(\delaySend).index), sig * delaySend.clip(0, 1).lag(this.fxMixLag));
        Out.ar(\reverbSendOut.kr(this.mixBus(\reverbSend).index), sig * reverbSend.clip(0, 1).lag(this.fxMixLag));
    }
}
