// engine_check.scd
// Runtime check of lib/Engine_Strata.sc against the real norns CroneEngine
// and CroneAudioContext classes. Run through test/run_engine_check.sh, which
// sets up the class library. Boots a local scsynth (on UDP port $STRATA_SC_PORT, default 57110); the engine's output is
// routed to a private bus so nothing is audible.
//
// This file is the runner: it boots the server, builds the engine and runs
// the area files test/engine_check/<area>.scd in areaOrder (the areas named
// in $STRATA_ENGINE_CHECK_AREAS, comma- or space-separated, or every area
// file present but the onDemandAreas). Each area file returns a function of the helper Event h
// (below), which holds the shared helpers and the engine. Call a helper as
// a method: h.check(condition, "area: message"), h.command(\voiceOn, ...).
// Each area stops the voices it started (h.stopAllVoices); after it the
// runner checks that no voice, grain or mod synth is left, clears every slot
// so the next area starts from empty slots, and posts the area's time.
(
var server = Server.local;
var failures = 0;
// A failed precondition (an unknown area, a bad port) stops the run before
// a server boots: sclang's 1.exit only asks it to quit, so what follows still
// runs, and the start below is gated on this instead (#485)
var startFailed = false;
// The fixed order the areas run in; an absent 3.2 file is skipped
var areaOrder = [\structure, \voices, \grains, \lifecycle, \memory, \buffers, \files, \effects, \delay, \shimmer, \reverb, \mix,
    \performance, \rings, \freeze, \variation, \tuning, \loops, \record, \waveform, \positions, \modulation, \envelopes, \notes, \onsets, \types, \outrings, \soak];
// Areas that run only when $STRATA_ENGINE_CHECK_AREAS names them, never in
// a full run or a CI shard: the soak (docs/notes/engine/files.md, #131)
var onDemandAreas = [\soak];
var testDir = thisProcess.nowExecutingPath.dirname;
var areaPath = { arg name; testDir +/+ "engine_check" +/+ (name.asString ++ ".scd") };
var areasText = "STRATA_ENGINE_CHECK_AREAS".getenv ? "";
var requested = areasText.split($,).collect({ arg part; part.split($ ) }).flatten
    .collect({ arg name; name.select({ arg char; char.isSpace.not }) }).reject(_.isEmpty).collect(_.asSymbol);
var missingAreas = requested.reject({ arg name; areaOrder.includes(name) and: { File.exists(areaPath.(name)) } });
var areas = if (missingAreas.notEmpty) {
    ("ENGINE CHECK FAILED: no area " ++ missingAreas[0]).postln;
    startFailed = true;
    1.exit;
    [];
} {
    areaOrder.select({ arg name; File.exists(areaPath.(name))
        and: { if (requested.isEmpty) { onDemandAreas.includes(name).not } { requested.includes(name) } } })
};
// The run's own deadline (s): run_engine_check.sh passes 30 s less than its
// timeout ($ENGINE_CHECK_TIMEOUT, 3900 by default), so a long soak can be given more
var deadline = { var given = ("STRATA_ENGINE_CHECK_DEADLINE".getenv ? "").asInteger; if (given > 0) { given } { 3870 } }.value;
var context, engine, h, running, runChecks, bootFailed, portAnswered, statusResponder, booted = false;
// The voice defs are the engine's type list (3.8: voiceTypeDefs), read once
// the engine is built (readVoiceDefs), so a type package edits no list here
var voiceDefs, allDefs, engineVoiceDefs;
var grainDefs = [\strataGrainRing, \strataGrainBuf];
var readVoiceDefs = { arg target;
    voiceDefs = target.voiceTypeDefs.asArray;
    allDefs = voiceDefs ++ [\strataMod, \strataGrainRing, \strataGrainBuf, \strataVoiceMix, \strataInput, \strataRecord, \strataRingWrite,
        \strataFilter, \strataDelay, \strataReverb, \strataMaster];
    engineVoiceDefs = voiceDefs ++ grainDefs ++ [\strataMod];
};
// Every /poll/value message the run receives, and each poll's values as
// they arrive, by poll index (a List each): the helpers read one poll's
// values instead of scanning every message, which grow all run long. Each
// List is made with room for pollListCapacity entries, so it never grows
// while the run receives messages: on sclang 3.13 a List that grows past
// 128 entries (its Array then becomes a big object) inside an OSC handler
// while a long save allocates corrupted the collector (a count assertion), every
// time, once about 128 polls had arrived (the 300 s soak's tenth round,
// #131). The end of the run checks that none outgrew it.
var pollListCapacity = 16384;
var pollMessages = List.new(pollListCapacity);
var pollValueLists = IdentityDictionary.new(16);
// scsynth's UDP port: STRATA_SC_PORT (default 57110), so checks in different
// worktrees can run side by side on one machine
var scPortText = "STRATA_SC_PORT".getenv;
var scPort = if(scPortText.isNil or: { scPortText.size == 0 }, 57110, {
    // asInteger turns "abc" into 0, so accept digits only
    if(scPortText.every({ arg char; char.isDecDigit }).not or: { scPortText.asInteger.inclusivelyBetween(1, 65535).not }) {
        ("ENGINE CHECK FAILED: STRATA_SC_PORT must be a port number from 1 to 65535, got \"" ++ scPortText ++ "\"").postln;
        startFailed = true;
        1.exit;
    };
    scPortText.asInteger
});
var scratchRoot = Platform.defaultTempDir +/+ ("strata-engine-check-" ++ Date.getDate.stamp ++ "-" ++ scPort);
var chainDefs = [\strataFilter, \strataDelay, \strataReverb, \strataMaster];

// Check-only copies of 3.2's \strataRecord and grain SynthDefs, built once
// under their own names and exposed on h (h.def32). They are the text of
// 3.2's defs and of the grainBody, readers, slotGrainPos, voiceFilter (with
// 3.2's multimodeFilter: RLPF, RHPF and BPF, so the mix area's per-type
// comparisons hold each type against 3.2's filter, never against the
// engine's own code, #365) and voiceOutput the defs call (with this.
// written e.), so the 3.3 packages' changes to those methods never reach
// them and a later comparison against 3.2's sound stays one. The stable
// helpers they call (openedGate, killFade, panBalance, grainRate, grainDur,
// grainPan, scanRate, ringScanOffset and the ring constants) are still the
// engine's own. The voiceOutput copy is 3.8's plain law (the dry bus the
// signal times dry, each send the signal times that send; its dry argument
// 1 in the verbatim 3.2 defs, which had none), so the comparisons against
// 3.2's sound hold 3.2's defs with 3.8's output law. It writes the send
// buses by its default control values; every comparison sets them through
// the control names (delaySendOut, reverbSendOut) on both synths.
// Each def also bakes in this engine's scaleBuffer bufnum at def time
// (grainRate's quantize), so replaceEngine builds them again with the new
// engine.
var tail32;
var addDefs32 = { arg e;
    var multimodeFilter32 = { arg sig, cutoff, res, type, wet;
        var rq = 1 - (res * 0.95);
        var filtered = [
            RLPF.ar(sig, cutoff, rq),
            RHPF.ar(sig, cutoff, rq),
            BPF.ar(sig, cutoff, rq)
        ].collect({ arg each, index; each * BinaryOpUGen('==', type, index).lag(0.02) }).sum;
        sig + ((filtered - sig) * wet)
    };
    var voiceFilter32 = { arg sig, filterType, filterFreq, filterRes, filterMix;
        multimodeFilter32.(sig, filterFreq.lag(0.05).clip(20, 20000), filterRes.clip(0, 1), filterType.round,
            filterMix.lag(0.05).clip(0, 1))
    };
    var voiceOutput32 = { arg sig, out, mirrorOut, mirrorLevel, delaySend, reverbSend, dry;
        Out.ar(out, sig * dry.clip(0, 1).lag(e.fxMixLag));
        Out.ar(\delaySendOut.kr(e.mixBus(\delaySend).index), sig * delaySend.clip(0, 1).lag(e.fxMixLag));
        Out.ar(\reverbSendOut.kr(e.mixBus(\reverbSend).index), sig * reverbSend.clip(0, 1).lag(e.fxMixLag));
        Out.ar(mirrorOut, sig * mirrorLevel);
    };
    // (3.2's clips: control-rate Clips that read a grain's bounds once per
    // block (#304). The comparisons run the draws off, so the bounds never
    // change between grains there and the engine's audio-rate max and min
    // give the same starts.)
    var slotGrainPos32 = { arg trig, bufPos, scanPhase, spreadDraw, rate, durFrames, validFrames, loopStart, loopLength;
        var reverse = rate < 0;
        var lowest = durFrames * reverse;
        var highest = (validFrames - e.grainEndMargin - (durFrames * (1 - reverse))).max(lowest);
        var first = loopStart.clip(0, 1);
        var loopFirst = (first * validFrames).clip(lowest, highest);
        var loopLast = ((first + loopLength.clip(0, 1)).min(1) * validFrames).clip(loopFirst, highest);
        var frame = loopFirst + ((bufPos + scanPhase + spreadDraw).wrap(0, 1) * (loopLast - loopFirst));
        frame / validFrames.max(1)
    };
    // 3.2's ring reader except in the block where the head wraps (#307):
    // there 3.2 started a grain up to a ring back, and only the engine's
    // grain would then be in the right place
    var ringGrainReader32 = { arg bufL, bufR, phaseBus, posSpread, history, bufScan, freeze;
        { arg trig, rate, dur, mode;
            var ringRate = rate.clip2(e.ringMaxRate);
            var ahead = (ringRate - 1).max(0);
            var length = dur + (mode * ((dur / ahead.max(1)) - dur));
            var spread = TRand.ar(0, posSpread * e.ringSpreadSeconds, trig) * (1 - mode);
            var lookback = e.ringReadMargin + history.clip(0, e.historySeconds) + spread + (ahead * length)
                + e.ringScanOffset(bufScan, freeze);
            var frames = BufFrames.kr(bufL), back = lookback * SampleRate.ir;
            var head = In.kr(phaseBus, 1);
            var shifted = head - (frames * (head >= (frames * 0.5)));
            var wrapBlock = head < e.context.server.options.blockSize;
            var start = Select.ar(wrapBlock, [head - back, shifted - back]).wrap(0, frames);
            (bufL: bufL, bufR: bufR, rate: ringRate, dur: length, pos: start / frames, level: 1)
        }
    };
    var slotGrainReader32 = { arg bufnumL, bufnumR, bufFrames, bufRateScale, bufPos, bufRate, bufScan, posSpread,
        freeze, loopStart, loopLength;
        { arg trig, rate, dur, mode;
            var serverScale = BufRateScale.kr(bufnumL);
            var slotRate = rate * bufRate * (bufRateScale / serverScale);
            var validFrames = Gate.kr(bufFrames, bufFrames > 0);
            var readRate = (slotRate * serverScale).abs.max(0.001);
            var grainDur = dur.min((validFrames - e.grainEndMargin).max(0) / (readRate * SampleRate.ir));
            var grainFrames = grainDur * SampleRate.ir * readRate;
            var scanPhase = Phasor.ar(0, e.scanRate(bufScan, freeze) * SampleDur.ir, 0, 1);
            var spreadDraw = TRand.ar(posSpread * -0.5, posSpread * 0.5, trig);
            var start = slotGrainPos32.(trig, bufPos, scanPhase, spreadDraw, slotRate, grainFrames, validFrames,
                loopStart, loopLength);
            (bufL: bufnumL, bufR: bufnumR, rate: slotRate, dur: grainDur,
                pos: start * (validFrames / BufFrames.kr(bufnumL)),
                level: (bufFrames > 0).lag(0.05))
        }
    };
    var grainBody32 = { arg controls, reader;
        var c = controls, env, accent, modSigs, modSig, rateMod, bendRate, grainMode, mode, trig;
        var vary, rate, dur, read, panOffset, left, right, sig;
        env = EnvGen.kr(Env.asr(0.1, 1, e.grainRelease), e.openedGate(c[\gate]), doneAction: 2) * e.killFade(c[\kill]);
        accent = EnvGen.kr(Env.perc(0.005, 0.4), c[\t_trig], levelScale: c[\velocity]);
        modSigs = c[\modBuses].collect({ arg bus; In.kr(bus, 1) });
        modSig = (modSigs * c[\modAmpAmts]).sum.clip(-2, 2) * c[\modLevel];
        rateMod = (modSigs * c[\modFreqAmts]).sum.clip(-0.9, 2);
        bendRate = 1 + (c[\rateLevel] * ((c[\bend] * (1 + rateMod)) - 1));
        grainMode = c[\grainMode];
        mode = grainMode.round.clip(0, 1);
        trig = Select.ar(mode, [Impulse.ar(c[\grainDensity]), T2A.ar(c[\t_trig])]);
        vary = (
            reverseProb: c[\reverseProb], pitchJitter: c[\pitchJitter], intervals: c[\intervals],
            intervalCount: c[\intervalCount], intervalProb: c[\intervalProb], quantize: c[\quantize], scaleNote: c[\scaleNote]
        );
        rate = e.grainRate(trig, c[\pitchShift], bendRate, vary);
        dur = e.grainDur(trig, c[\grainSize], c[\sizeJitter]).min(e.grainMaxSeconds);
        read = reader.value(trig, rate, dur, mode);
        panOffset = e.grainPan(trig, c[\panJitter]);
        left = GrainBuf.ar(2, trig, read[\dur], read[\bufL], read[\rate], read[\pos], 2,
            (panOffset - 1).clip(-1, 1), c[\envBuf], e.maxGrains);
        right = GrainBuf.ar(2, trig, read[\dur], read[\bufR], read[\rate], read[\pos], 2,
            (panOffset + 1).clip(-1, 1), c[\envBuf], e.maxGrains);
        sig = left + right;
        sig = Balance2.ar(sig[0], sig[1], LFNoise1.kr(2).range(c[\panSpread].neg, c[\panSpread]));
        sig = e.panBalance(sig, c[\pan]);
        sig = voiceFilter32.(sig, c[\filterType], c[\filterFreq], c[\filterRes], c[\filterMix]);
        sig = sig * env * read[\level] * c[\ringLevel].lag(0.05)
            * (c[\amp] * (1 + modSig) * (1 + (accent * c[\accentAmt]))).clip(0, 2);
        voiceOutput32.(sig, c[\out], c[\mirrorOut], c[\mirrorLevel], c[\delaySend], c[\reverbSend], DC.kr(1));
    };
    var grainControls32 = { arg out, gate, grainSize, grainDensity, pitchShift, posSpread, panSpread, envBuf, grainMode,
        t_trig, velocity, amp, bend, kill, pan, accentAmt, mirrorOut, mirrorLevel, modLevel, rateLevel,
        modBus1, modBus2, modBus3, modAmpAmt1, modAmpAmt2, modAmpAmt3, modFreqAmt1, modFreqAmt2, modFreqAmt3,
        ringLevel, reverseProb, pitchJitter, panJitter, sizeJitter,
        interval1, interval2, interval3, interval4, interval5, interval6, interval7, interval8,
        intervalCount, intervalProb, quantize, scaleNote, filterType, filterFreq, filterRes, filterMix, delaySend, reverbSend;
        (
            out: out, gate: gate, grainSize: grainSize, grainDensity: grainDensity, pitchShift: pitchShift,
            posSpread: posSpread, panSpread: panSpread, envBuf: envBuf, grainMode: grainMode,
            t_trig: t_trig, velocity: velocity, amp: amp, bend: bend, kill: kill, pan: pan,
            accentAmt: accentAmt, mirrorOut: mirrorOut, mirrorLevel: mirrorLevel, modLevel: modLevel,
            rateLevel: rateLevel, modBuses: [modBus1, modBus2, modBus3],
            modAmpAmts: [modAmpAmt1, modAmpAmt2, modAmpAmt3], modFreqAmts: [modFreqAmt1, modFreqAmt2, modFreqAmt3],
            ringLevel: ringLevel, reverseProb: reverseProb, pitchJitter: pitchJitter, panJitter: panJitter,
            sizeJitter: sizeJitter,
            intervals: [interval1, interval2, interval3, interval4, interval5, interval6, interval7, interval8],
            intervalCount: intervalCount, intervalProb: intervalProb, quantize: quantize, scaleNote: scaleNote,
            filterType: filterType, filterFreq: filterFreq, filterRes: filterRes, filterMix: filterMix,
            delaySend: delaySend, reverbSend: reverbSend
        )
    };
    tail32 = (voiceFilter: voiceFilter32, voiceOutput: voiceOutput32);
    SynthDef(\strataCheckRecord32, {
        arg in, bufnumL, bufnumR, level=1, duration=1, framesOut;
        var sig = In.ar(in, 2) * level;
        RecordBuf.ar(sig[0], bufnumL, loop: 0, doneAction: 2);
        RecordBuf.ar(sig[1], bufnumR, loop: 0);
        Out.kr(framesOut, Sweep.kr(0, SampleRate.ir));
        Line.kr(0, 0, duration, doneAction: 2);
    }).add;
    SynthDef(\strataCheckGrainRing32, {
        arg out, gate=1, bufL=0, bufR=0, phaseBus=0, bufScan=0,
        grainSize=0.1, grainDensity=20, pitchShift=1, posSpread=0.5, panSpread=0.5,
        envBuf = -1, grainMode=0, t_trig=0, velocity=1, amp=1, bend=1, kill=0, pan=0,
        accentAmt=0, mirrorOut=0, mirrorLevel=0, modLevel=0, rateLevel=1,
        modBus1=0, modBus2=0, modBus3=0,
        modAmpAmt1=0, modAmpAmt2=0, modAmpAmt3=0,
        modFreqAmt1=0, modFreqAmt2=0, modFreqAmt3=0,
        history=0, ringLevel=1, freeze=0, freezeMode=0,
        reverseProb=0, pitchJitter=0, panJitter=0, sizeJitter=0,
        interval1=0, interval2=0, interval3=0, interval4=0,
        interval5=0, interval6=0, interval7=0, interval8=0,
        intervalCount=0, intervalProb=1, quantize=0, scaleNote=60,
        loopStart=0, loopLength=1,
        filterType=0, filterFreq=5000, filterRes=0.5, filterMix=0,
        delaySend=1, reverbSend=1;
        var controls = grainControls32.(out, gate, grainSize, grainDensity, pitchShift, posSpread, panSpread, envBuf, grainMode,
            t_trig, velocity, amp, bend, kill, pan, accentAmt, mirrorOut, mirrorLevel, modLevel, rateLevel,
            modBus1, modBus2, modBus3, modAmpAmt1, modAmpAmt2, modAmpAmt3, modFreqAmt1, modFreqAmt2, modFreqAmt3,
            ringLevel, reverseProb, pitchJitter, panJitter, sizeJitter,
            interval1, interval2, interval3, interval4, interval5, interval6, interval7, interval8,
            intervalCount, intervalProb, quantize, scaleNote, filterType, filterFreq, filterRes, filterMix, delaySend, reverbSend);
        grainBody32.(controls, ringGrainReader32.(bufL, bufR, phaseBus, posSpread, history, bufScan, freeze));
    }).add;
    SynthDef(\strataCheckGrainBuf32, {
        arg out, gate=1, bufnumL=0, bufnumR=0, bufFrames=1, bufRateScale=1, bufPos=0, bufRate=1, bufScan=0,
        grainSize=0.1, grainDensity=20, pitchShift=1, posSpread=0.5, panSpread=0.5,
        envBuf = -1, grainMode=0, t_trig=0, velocity=1, amp=1, bend=1, kill=0, pan=0,
        accentAmt=0, mirrorOut=0, mirrorLevel=0, modLevel=0, rateLevel=1,
        modBus1=0, modBus2=0, modBus3=0,
        modAmpAmt1=0, modAmpAmt2=0, modAmpAmt3=0,
        modFreqAmt1=0, modFreqAmt2=0, modFreqAmt3=0,
        history=0, ringLevel=1, freeze=0, freezeMode=0,
        reverseProb=0, pitchJitter=0, panJitter=0, sizeJitter=0,
        interval1=0, interval2=0, interval3=0, interval4=0,
        interval5=0, interval6=0, interval7=0, interval8=0,
        intervalCount=0, intervalProb=1, quantize=0, scaleNote=60,
        loopStart=0, loopLength=1,
        filterType=0, filterFreq=5000, filterRes=0.5, filterMix=0,
        delaySend=1, reverbSend=1;
        var controls = grainControls32.(out, gate, grainSize, grainDensity, pitchShift, posSpread, panSpread, envBuf, grainMode,
            t_trig, velocity, amp, bend, kill, pan, accentAmt, mirrorOut, mirrorLevel, modLevel, rateLevel,
            modBus1, modBus2, modBus3, modAmpAmt1, modAmpAmt2, modAmpAmt3, modFreqAmt1, modFreqAmt2, modFreqAmt3,
            ringLevel, reverseProb, pitchJitter, panJitter, sizeJitter,
            interval1, interval2, interval3, interval4, interval5, interval6, interval7, interval8,
            intervalCount, intervalProb, quantize, scaleNote, filterType, filterFreq, filterRes, filterMix, delaySend, reverbSend);
        grainBody32.(controls, slotGrainReader32.(bufnumL, bufnumR, bufFrames, bufRateScale, bufPos, bufRate,
            bufScan, posSpread, freeze, loopStart, loopLength));
    }).add;
};

// The last check's line, which a lost sync's failure names (awaitSync)
var lastCheck = "the run's start";
var check = { arg condition, message;
    lastCheck = message;
    if (condition == true) {
        ("ok   " ++ message).postln;
    } {
        failures = failures + 1;
        ("FAIL " ++ message).postln;
    };
};
// A check that could not measure here (#1375: sclang too late for it in
// every attempt, or a permission root ignores) posts "unmeasured <its
// line>", never an ok line: it fails nothing (the machine is to blame,
// not the engine), but run_engine_check.sh keeps and counts the lines and
// the 3.13 classifier sums them, so a check that stopped measuring for
// good shows in every run's summary
var notMeasured = { arg message;
    lastCheck = message;
    ("unmeasured " ++ message).postln;
};

// Each engine's commands, taken when it is built: engine -> name ->
// [the function matron's OSC would call, its path]. A second engine on the
// same server (startEngine) re-registers the same OSCdefs, which would
// otherwise run its commands for the first one.
var engineCommands = IdentityDictionary.new;
var takeCommands = { arg target;
    var table = IdentityDictionary.new;
    target.commands.do({ arg cmd; table[cmd.name] = [cmd.oscdef.func, ("/command/" ++ cmd.name).asSymbol] });
    engineCommands[target] = table;
};

// Invoke a registered engine command exactly as matron's OSC would.
var commandTo = { arg target, name ... args;
    var entry = engineCommands[target] !? { arg table; table[name] };
    if (entry.isNil) { Error("no command " ++ name).throw };
    entry[0].value([entry[1]] ++ args);
};
var command = { arg name ... args; commandTo.(engine, name, *args) };

var formatOf = { arg name;
    var entry = engine.commands.detect({ arg cmd; cmd.name == name });
    if (entry.isNil) { nil } { entry.format.asString };
};

// Wait (inside the check routine) for a reply that signals condition, at
// most timeout seconds: a reply that never comes (a node or control the
// engine does not have, a server that went away) fails the check instead
// of hanging it. Returns true if the reply arrived.
var awaitReply = { arg condition, timeout = 5;
    var timedOut = false;
    SystemClock.sched(timeout, {
        if (condition.test.not) { timedOut = true; condition.test = true; condition.signal };
        nil
    });
    condition.wait;
    if (timedOut) { failures = failures + 1; ("FAIL no server reply within % s".format(timeout)).postln };
    timedOut.not
};

// A reply the check routine waits for must be its own, and its wait must
// end. Time it in wall time, even when the checking Routine's logical time
// lags, and remove its responder on every exit. sclang reads its socket
// only between language calls, so a burst of replies (a high engine's
// free, a flood of probes) can fill the socket's receive buffer, and the
// kernel then drops what comes next: the run's /synced among them (#1119,
// #1348; the drop counts in /proc/net/udp). Returns the reply, or nil
// after replySeconds. kind begins the retry line ("teardown" or "sync").
// resend (send unless given) is what the retry sends, and retryNote (an
// optional text) what the retry line adds about it.
var replySeconds = 5, retrySeconds = 1;
var boundedReply = { arg kind, stage, path, template, send, resend, retryNote;
    var ready = Condition(false), reply, start = Main.elapsedTime, retry;
    var watcher = OSCFunc({ arg msg; reply = msg; ready.test = true; ready.signal },
        path, server.addr, argTemplate: template);
    var timer = Routine({ if (reply.isNil) { ready.test = true; ready.signal } });
    protect {
        SystemClock.schedAbs(start + replySeconds, timer);
        if (path == '/synced') {
            // Only the barrier is idempotent and uniquely tagged. A matching
            // reply acknowledges only the commands that reached scsynth
            // before its /sync: a lone /sync's reply says nothing of commands
            // that traveled in a lost datagram, so a retry that must vouch
            // for them sends them again with it (awaitSync, #1373).
            retry = Routine({
                if (reply.isNil and: { Main.elapsedTime < (start + replySeconds) }) {
                    ("% %: %: retry /sync % after % s without /synced%".format(
                        kind, running ? "engine", stage, template[0], retrySeconds, retryNote ? "")).postln;
                    (resend ? send).value;
                };
            });
            SystemClock.schedAbs(start + retrySeconds, retry);
        };
        send.value;
        ready.wait;
    } { watcher.free; timer.stop; retry !? { retry.stop } };
    reply
};
// A teardown barrier's missing reply raises. A timed-out query must not
// look like an empty group.
var teardownReply = { arg stage, path, template, send;
    var reply = boundedReply.("teardown", stage, path, template, send);
    if (reply.isNil) {
        Error("% teardown: %: no % % within % s".format(running ? "engine", stage, path, template, replySeconds)).throw;
    };
    reply
};
var teardownSync = { arg stage;
    var id = UniqueID.next;
    teardownReply.(stage, '/synced', [id], { server.sendMsg('/sync', id) });
};
// A sync inside the checks (#1348; Server's own sync waits for ever): the
// server's /synced for a /sync of its own, sent once more after a second
// without it, so a reply the kernel dropped costs one failed check (a FAIL
// line naming the area, the stage and the wait) and the area goes on.
// stage (optional) says what the sync follows; the line also names the
// last check's. onLost takes the failure line in place of the FAIL (the
// helper's own check). messages (the runner's paced groups) go in one
// bundle with the first /sync, as Server's sync(nil, messages) sends them.
// The reply to a lone /sync would not say whether a lost bundle's commands
// ran (#1373), so with twice true (pacedGroup: every command safe to send
// twice) the retry sends the whole bundle again, and either copy's reply
// vouches for a whole copy of the commands; otherwise the retry sends the
// /sync alone, and a reply that comes only after it fails as a lost one
// does: whether the commands ran is unknown. A resent group is done only
// once one more /sync, sent after the second copy, is answered: a reply
// that left scsynth before that copy arrived (sclang slow to read it)
// would leave the copy's commands running into the next step, an
// asynchronous /b_alloc swapping a zeroed buffer in under a probe, and
// scsynth answers a /sync only after every command that came before it.
// Returns whether the reply came and vouches for the commands.
var awaitSync = { arg stage, onLost, messages, twice = false;
    var id = UniqueID.next, after = "after \"" ++ lastCheck ++ "\"", message, alone = { server.sendMsg('/sync', id) };
    var bundle = messages !? { { server.sendBundle(nil, *(messages ++ [['/sync', id]])) } }, retried = false, resent = false, reply;
    var given = stage;
    stage = if (stage.isNil) { after } { stage ++ ", " ++ after };
    reply = boundedReply.("sync", stage, '/synced', [id], bundle ? alone,
        case { bundle.isNil } { alone } { twice } { { resent = true; bundle.value } } { { retried = true; alone.value } },
        if (bundle.notNil and: { twice }) { " (sent again with the group's commands, %)".format(messages.size) });
    case
    { reply.isNil } {
        message = "%: %: no /synced % within % s (a reply lost; the area goes on)".format(
            running ? "engine", stage, id, replySeconds);
    }
    { retried } {
        message = "%: %: /synced % came only after the /sync was sent again alone, and its commands (%) are not safe to send twice: whether they ran is unknown".format(
            running ? "engine", stage, id, messages.collect({ arg each; each[0] }).asSet.asArray.sort.join(", "));
    };
    case
    { message.notNil } {
        if (onLost.notNil) { onLost.value(message) } { check.(false, message) };
        false
    }
    { resent } { awaitSync.((given ? "a paced group") ++ ": its second copy done", onLost) }
    { true }
};
// A sync of the run's setup, before any area (#1353): a server that never
// answers it leaves the defs or the context in doubt, and every area after
// would fail for that. So a give-up stops the run: one error naming the
// stage, which the run's handler reports as an exception, as one in an area.
var setupSync = { arg stage;
    awaitSync.(stage, {
        Error("setup: the server did not answer the setup's sync (%) within % s; the run stops".format(stage, replySeconds)).throw
    })
};

// Depth-first list of synth def names under a node, from /g_queryTree.
var synthNames = { arg group, teardownStage, visit, send, firstChild;
    var condition = Condition(false), reply, list = List.new, index = 2, parse;
    var template = [0, group.nodeID], query = ['/g_queryTree', group.nodeID, 0];
    if (teardownStage.notNil) {
        if (firstChild.notNil) { template = template ++ [nil, firstChild] };
        reply = teardownReply.(teardownStage, '/g_queryTree.reply', template,
            { if (send.isNil) { server.sendMsg(*query) } { send.value(query) } });
    } {
        OSCFunc({ arg msg; reply = msg; condition.test = true; condition.signal },
            '/g_queryTree.reply', server.addr, argTemplate: template).oneShot;
        server.sendMsg(*query);
        if (awaitReply.(condition).not) { reply = [nil, 0, 0, 0] };  // parses as an empty tree
    };
    parse = {
        var numChildren = reply[index + 1];
        visit.value(reply[index], if (numChildren == -1) { reply[index + 2].asSymbol });
        index = index + 2;
        if (numChildren == -1) {
            list.add(reply[index].asSymbol);
            index = index + 1;
        } {
            numChildren.do({ parse.value });
        };
    };
    parse.value;
    list
};

// Depth-first list of the synths under a node with their controls, from
// /g_queryTree with controls: one Event (id, def, controls) per synth. One
// reply, so it never asks a synth that is freeing in the meantime.
var synthNodes = { arg group;
    var condition = Condition(false), reply, list = List.new, index = 2, parse;
    OSCFunc({ arg msg; reply = msg; condition.test = true; condition.signal },
        '/g_queryTree.reply', server.addr, argTemplate: [1, group.nodeID]).oneShot;
    server.sendMsg('/g_queryTree', group.nodeID, 1);
    if (awaitReply.(condition).not) { reply = [nil, 0, 0, 0] };  // parses as an empty tree
    parse = {
        var nodeID = reply[index], numChildren = reply[index + 1], def, controls;
        index = index + 2;
        if (numChildren == -1) {
            def = reply[index].asSymbol;
            controls = IdentityDictionary.new;
            reply[index + 1].do({ arg pair;
                controls[reply[index + 2 + (pair * 2)].asSymbol] = reply[index + 3 + (pair * 2)];
            });
            index = index + 2 + (reply[index + 1] * 2);
            list.add((id: nodeID, def: def, controls: controls));
        } {
            numChildren.do({ parse.value });
        };
    };
    parse.value;
    list
};

// Wait (inside the check routine) until condition is true or timeout passes
var waitFor = { arg condition, timeout = 3;
    var elapsed = 0;
    while { condition.value.not and: { elapsed < timeout } } { 0.05.wait; elapsed = elapsed + 0.05 };
    condition.value
};

// Wait (inside the check routine) until a load into a slot is in place on
// target (h.engine unless given), never for a time (#706): its check
// passed, its reads ended and its peaks file is written, when the engine
// gives the slot the file's frames (applyLoad, writeSlotPeaks). load is the
// load's number (the slot's newest unless given: a later load the engine
// rejects is counted too, but never takes effect). From the command until
// then the count is 0 (a long file's from its check's end), and
// loadsSuperseded reaches the load's number only once it takes effect, so
// an earlier load's frames never pass for it. Then a sync, so the lengths
// the engine sent the slot's grain synths are on the server. A load not in
// place within timeout (one that failed, or was superseded) fails the
// check, its line beginning with area. Returns whether it was.
var awaitLoad = { arg slot, target, timeout = 5, area = "check", load;
    var inPlace;
    target = target ? engine;
    load = load ? target.bufferLoads[slot];
    inPlace = waitFor.({ (target.loadsSuperseded(slot) >= load) and: { target.bufferFrames[slot] > 0 } }, timeout);
    awaitSync.("slot %'s load % in place".format(slot, load));
    if (inPlace.not) {
        check.(false, "%: slot %'s load % is in place within % s (% frames; loads superseded %)".format(
            area, slot, load, timeout, target.bufferFrames[slot], target.loadsSuperseded(slot)));
    };
    inPlace
};

// Wait (inside the check routine) until a slot's recording has ended on
// target (h.engine unless given), never for a time (#718): no record synth
// and no take left, which the engine clears only after a kept take's peaks
// file is in place and its length set (endTake), or when the take is
// canceled. A take's frames, like a load's, come only once its peaks file
// is written, so a fixed wait past its length read 0 frames on a slow
// runner. Then a sync, so the length the engine sent the slot's grain
// synths is on the server. A recording still running or awaited after
// timeout (counted from the call: give a long take its length on top)
// fails the check, its line beginning with area. Returns whether it ended.
var awaitTake = { arg slot, target, timeout = 5, area = "check";
    var takes, ended;
    target = target ? engine;
    takes = target.areaState[\record][\takes];
    ended = waitFor.({ target.recordSynths[slot].isNil and: { takes[slot].isNil } }, timeout);
    awaitSync.("slot %'s recording ended".format(slot));
    if (ended.not) {
        check.(false, "%: slot %'s recording ends within % s (% frames; record synth %, take %)".format(
            area, slot, timeout, target.bufferFrames[slot], target.recordSynths[slot].notNil, takes[slot].notNil));
    };
    ended
};

// true when some UGen of the SynthDef reads the named control (it is not
// declared and left unused)
var controlFeedsAUGen = { arg defName, controlName;
    var desc = SynthDescLib.global.at(defName);
    var control = desc.controls.detect({ arg each; each.name == controlName });
    control.notNil and: { desc.def.children.any({ arg ugen;
        (ugen.inputs ? []).any({ arg input;
            input.isKindOf(OutputProxy) and: { input.source.isKindOf(Control) }
                and: { (input.source.specialIndex + input.outputIndex) == control.index }
        })
    }) }
};

// A voice's synths as the engine tracks them: [voice synth, grain synth, mod synth]
var voiceTrio = { arg voice;
    [engine.voiceKey(voice), engine.grainKey(voice), engine.modKey(voice)].collect({ arg key; engine.synths[key] })
};

// Test sound built from C primitives, never a sclang function per sample:
// on sclang 3.13 (norns' version, CI's) millions of small calls pile up
// garbage-collector work until it fails (#131; docs/notes/engine/files.md).
// A Signal of `size` samples repeating `values`, an Array (putEach wraps
// its values; it reads keys and values as Arrays, so never pass it a
// FloatArray or Signal)
var repeating = { arg size, values;
    if (size < 1) { Signal.new } { Signal.newClear(size).putEach((0 .. size - 1), values) }
};
// A stereo FloatArray of two mono channels of one size (Signals or Arrays):
// at with an index Array returns an Array, which putEach takes
var stereoOf = { arg left, right;
    var size = left.size, frames = (0 .. size - 1), stereo = FloatArray.newClear(size * 2);
    if (size > 0) {
        stereo.putEach((0, 2 .. (size * 2) - 2), left.at(frames));
        stereo.putEach((1, 3 .. (size * 2) - 1), right.at(frames));
    };
    stereo
};
// A Signal of `size` samples counting 0, 1, 2, ... (Signal arithmetic
// scales it: rampSignal.(n) / n rises from 0 toward 1)
var rampSignal = { arg size;
    var steps = (0 .. size - 1);
    Signal.newClear(size).putEach(steps, steps)
};
// `frames` frames from startFrame of a mono signal that repeats `period`
// (an Array of one period's samples, built once with a function per sample)
var periodic = { arg period, startFrame, frames;
    repeating.(frames, period.rotate((startFrame % period.size).neg))
};
// A Signal of `size` samples of noise up to ±level: 4801 random values
// (a period longer than a FLAC block) repeated
var noise = { arg size, level; repeating.(size, Array.fill(4801, { level.rand2 })) };
// Write `frames` frames of `values` (an Array: one constant per channel)
// to an open SoundFile, at most 65536 frames at a time. Every full chunk is
// the same, so it is built once and written again and again, and only a
// shorter last chunk is built apart: building one per chunk (an index Array
// of 131072 slots and a Signal each, 220 of them for a 300 s file) crashed
// sclang 3.13 in the 300 s save that followed (#207)
var writeConstantFrames = { arg file, frames, values;
    var chunkFrames = 65536, left = frames;
    var full = if (frames >= chunkFrames) { repeating.(chunkFrames * values.size, values) };
    while { left >= chunkFrames } { file.writeData(full); left = left - chunkFrames };
    if (left > 0) { file.writeData(repeating.(left * values.size, values)) };
};

// An open sound file compared in every sample with the file at `path`
// (a saved int16 file against the int16 source it was loaded from: the
// samples come back exactly). Both are read 65536 frames at a time, each
// chunk into a fresh Signal, and compared with Signal arithmetic (-, peak:
// C primitives, no Array of slots for the collector to scan). Returns [the
// largest difference (1 where the chunks differ in size), the frames compared].
var sameFrames = { arg file, path;
    var other = SoundFile.openRead(path), deviation = 0, frames = 0, ours, theirs;
    if (other.isNil) { [1, 0] } {
        while { ours = Signal.newClear(65536 * file.numChannels); file.readData(ours); ours.size > 0 } {
            theirs = Signal.newClear(65536 * other.numChannels);
            other.readData(theirs);
            deviation = deviation.max(if (theirs.size == ours.size) { (ours - theirs).peak } { 1 });
            frames = frames + (ours.size div: file.numChannels);
        };
        other.close;
        [deviation, frames]
    }
};

// Write `seconds` seconds at `rate` of a stereo signal to an open SoundFile,
// a second at a time: left repeating `period` (an Array, as periodic takes),
// right its negative. When a second holds whole periods (a 1000-frame period
// at 48 kHz) every second is the same, so one is built and written each
// time: a long file then allocates one second's arrays, not every second's
var writePeriodicSeconds = { arg file, period, seconds, rate;
    var build = { arg second; var left = periodic.(period, second * rate, rate); stereoOf.(left, left.neg) };
    var same = if ((rate % period.size) == 0) { build.(0) };
    seconds.do({ arg second; file.writeData(same ?? { build.(second) }) });
};

// Write a test sound file of constant per-channel values
var writeTestFile = { arg path, sampleRate, frames, values;
    var file = SoundFile.new.headerFormat_("WAV").sampleFormat_("int16")
        .numChannels_(values.size).sampleRate_(sampleRate);
    file.openWrite(path);
    writeConstantFrames.(file, frames, values);
    file.close;
};

// A buffer's samples (inside the check routine): frames frames from frame
// (-1: to its end), its channels interleaved, as a FloatArray; nil when
// the read gave up. Buffer.loadToFloatArray read the same file but waited
// on Server's own sync, inline in the check's routine, so a lost /synced
// held the shard to its deadline (#1855). Here the /b_write goes on its
// own and awaitSync waits for it (scsynth answers a /sync only once every
// command before it is done): a lost /synced costs the 5 s bound and a
// FAIL line naming the area and stage (or onLost takes it), and the area
// goes on; a lost /b_write leaves no file, which fails its own line. Each
// read writes a file of its own, deleted once read. A read that gave up
// keeps its path in lateReads (the latest lateReadsKept): a /b_write that
// ran only after it (scsynth's queue held past the bound) writes its file
// later, which the next read deletes; one written after the run's last
// read goes with the run's work folder at exit
var lateReadsKept = 16, lateReads = List.new(lateReadsKept);
var readBuffer = { arg buffer, frame = 0, frames = -1, stage, onLost;
    var path = scratchRoot +/+ "buffer-read-%-%.aiff".format(buffer.bufnum, UniqueID.next), file, values;
    lateReads.copy.do({ arg late; if (File.exists(late)) { File.delete(late); lateReads.remove(late) } });
    stage = stage ? "buffer %'s read".format(buffer.bufnum);
    server.sendMsg('/b_write', buffer.bufnum, path, "aiff", "float", frames.asInteger, frame.asInteger, 0);
    if (awaitSync.(stage, onLost)) {
        file = SoundFile.openRead(path);
        if (file.isNil) {
            check.(false, "%: %: no file from its /b_write (the command lost)".format(running ? "engine", stage));
        } {
            values = FloatArray.newClear(file.numFrames * file.numChannels);
            file.readData(values);
            file.close;
        };
    } {
        if (lateReads.size >= lateReadsKept) { lateReads.removeAt(0) };
        lateReads.add(path);
    };
    if (File.exists(path)) { File.delete(path) };
    values
};
// One frame's first sample (readBuffer), or nil
var bufferSample = { arg buffer, frame, stage, onLost;
    readBuffer.(buffer, frame, 1, stage, onLost) !? { arg values; values[0] }
};

var getControl = { arg synth, control;
    var condition = Condition(false), value;
    synth.get(control, { arg result; value = result; condition.test = true; condition.signal });
    awaitReply.(condition);
    value
};

// A control bus's first value (inside the check routine)
var readBusValue = { arg bus;
    var condition = Condition(false), value;
    bus.get({ arg result; value = result; condition.test = true; condition.signal });
    awaitReply.(condition);
    value
};

// A control bus's values (inside the check routine)
var readBus = { arg bus;
    var condition = Condition(false), values;
    bus.getn(bus.numChannels, { arg result; values = result; condition.test = true; condition.signal });
    awaitReply.(condition);
    values ? []
};
// The commands a paced group may send twice (#1373): a second copy leaves
// the server as one does, since nothing reads or writes a group's buffers
// or buses while it waits (the check routine waits, and no engine
// allocates a bufnum after its build). /b_alloc allocates the bufnum again,
// zeroed, and frees the first copy's memory; /b_free of a freed buffer
// frees nothing; /c_set, /c_setn and /c_fill write the same values again.
// Never with a completion message: every argument a number (or nil). Read
// without a leading slash, which scsynth takes either way (Buffer's free
// message has none).
var pacedTwice = [\b_alloc, \b_free, \c_set, \c_setn, \c_fill];
// A paced group of commands (measureWindows' allocations, zeroing and
// frees), one bundle with its sync (awaitSync): sent again whole when every
// command may run twice, else failed by a reply that only a lone retry
// earned. onLost takes the failure line. Returns whether the commands ran.
var pacedGroup = { arg stage, messages, onLost;
    awaitSync.(stage, onLost, messages, messages.every({ arg each;
        pacedTwice.includes(each[0].asString.replace("/", "").asSymbol) and: { each.drop(1).every({ arg value; value.isNil or: { value.isNumber } }) } }))
};
// Freeing a group can generate hundreds of /n_end replies. Drain them
// before asking its parent, whose answer also detects a lost /n_free.
var freeCheckedGroup = { arg group, stage;
    var parent = group.group, id = group.nodeID, present = false;
    server.sendBundle(nil, group.freeMsg);
    teardownSync.(stage);
    synthNames.(parent, stage, { arg node; if (node == id) { present = true } });
    if (present) { Error("%: group % still present after free".format(stage, id)).throw };
    group.free(false);
};
var checkedBundle = { arg stage, messages;
    pacedGroup.(stage, messages, { arg line; Error(line).throw });
};
// Keep the client handles reserved until the server has completed each
// /b_free and reported zero frames for every requested buffer number.
var freeCheckedBuffers = { arg buffers, stage;
    buffers.clump(32).do({ arg batch;
        var ids = batch.collect(_.bufnum), reply, info;
        checkedBundle.(stage, ids.collect({ arg id; ['/b_free', id] }));
        reply = teardownReply.(stage, '/b_info', [ids.first], { server.sendMsg('/b_query', *ids) });
        info = reply.drop(1).clump(4);
        if ((info.collect(_.first) != ids) or: { info.any({ arg row; row[1] != 0 }) }) {
            Error("%: expected freed buffers %, got %".format(stage, ids, info)).throw;
        };
    });
    // freeMsg uncaches the handle and returns its number to SC's allocator.
    // The /b_free represented by that message was already sent above.
    buffers.do(_.freeMsg);
};
var syncCommands = { arg stage, body;
    var groups = server.makeBundle(false, body).clump(32);
    groups.do({ arg messages, index;
        checkedBundle.("%, paced group %/%".format(stage, index + 1, groups.size), messages);
    });
};
// Both effects run all their window probes in one server bundle. One lost
// reply ends the shard: the watchdog runs on SystemClock while the check
// Routine is suspended, even inside a sync. Quitting this private
// server also releases the batch's nodes, buffers and outstanding replies.
var measureWindows = { arg area, seconds, count, group, prepare, launch, release;
    var start = Main.elapsedTime, deadline = start + (2 * seconds) + 10;
    var label = "%: % cases, % s of server audio".format(area, count, seconds);
    var condition = Condition(false), ended = 0, timer, buses, results;
    var stage = { arg name, allowance = 5;
        var now = Main.elapsedTime;
        ("batch %: % (+% s)".format(label, name, (now - start).round(0.01))).postln;
        timer !? { timer.stop };
        timer = Routine({
            ("ENGINE CHECK FAILED: batch % timed out at % after % s (%/% probes ended)".format(
                label, name, (Main.elapsedTime - start).round(0.01), ended, count)).postln;
            server.quit;
            1.exit;
        });
        // The caller's logical time can lag wall time after a slow step.
        SystemClock.schedAbs(deadline.min(now + allowance), timer);
    };
    // Buffer operations each return a /done datagram. Pace both directions:
    // one small bundle and its /synced before the next, so hundreds of
    // /done replies cannot crowd the barrier out of the UDP receive queue.
    // A group whose commands are not known to have run never leads to a
    // measurement of buffers or buses in an unknown state (#1373): one
    // never answered meets the stage's watchdog (its 5 s began before the
    // stage's first group), which ends the shard; one answered only by a
    // lone retry ends the batch with an error naming it, its stage and the
    // group.
    protect {
        stage.("setup sync");
        syncCommands.("batch %: setup".format(label), {
            buses = prepare.value;
            buses.do(_.setAll(0));
        });
        stage.("measurement", (2 * seconds) + 5);
        server.makeBundle(nil, {
            launch.value({ arg analysis;
                OSCFunc({
                    ended = ended + 1;
                    if (ended == count) { condition.test = true; condition.signal };
                }, '/n_end', server.addr, argTemplate: [analysis.nodeID]).oneShot;
            });
        });
        condition.wait;
        results = buses.collect({ arg bus, index;
            var ready = Condition(false), values;
            stage.("read windows %/% (bus %)".format(index + 1, count, bus.index));
            bus.getn(bus.numChannels, { arg reply; values = reply; ready.test = true; ready.signal });
            ready.wait;
            values
        });
        stage.("group free sync");
        freeCheckedGroup.(group, "a batch's group freed");
        stage.("buffer free sync");
        syncCommands.("batch %: release".format(label), release);
        ("batch %: end (+% s)".format(label, (Main.elapsedTime - start).round(0.01))).postln;
    } { timer !? { timer.stop } };
    results
};
// Reset a peak probe, wait, and read what it measured meanwhile
var measure = { arg probe, bus, seconds = 0.3;
    probe.set(\t_reset, 1);
    seconds.wait;
    readBus.(bus)
};

// true when n real-time memory probes of 256 KB (\strataCheckMemProbe), all
// started at once, allocate: the pool still has n * 256 KB free (in blocks
// of 256 KB). The probe bus is zeroed first, so a probe whose /s_new fails
// reads 0.
var probeFree = { arg count;
    var probeBus = Bus.control(server, count), probes, values;
    probeBus.setAll(0); awaitSync.("probeFree: its bus zeroed");
    probes = count.collect({ arg index;
        Synth(\strataCheckMemProbe, [\out, probeBus.index + index], engine.processGroup, \addToTail)
    });
    awaitSync.("probeFree: % probes started".format(count)); 0.1.wait;
    values = readBus.(probeBus);
    probes.do(_.free);
    awaitSync.("probeFree: its probes freed");
    probeBus.free;
    (values.size == count) and: { values.every({ arg value; value > 0.5 }) }
};

// Build an engine in a context and wait for its alloc. settings: an Event
// of Engine_Strata classvars (settingsDir, modelPath, meminfoPath) set for
// this build only (the previous values come back once it is built). A
// settingsDir or modelPath left out is a fresh folder below the check's temp
// dir and a model file that does not exist, so the performance area never
// reads or writes ~/dust and decides auto on an unknown board: standard.
var settingsBuilds = 0;
var buildEngine = { arg target, settings;
    // saved: [key, previous value] pairs (a Dictionary would drop a nil value)
    var done = Condition(false), built, saved = List.new;
    settings = (settings ? ()).copy;
    settingsBuilds = settingsBuilds + 1;
    if (settings[\settingsDir].isNil) { settings[\settingsDir] = scratchRoot +/+ ("settings" ++ settingsBuilds ++ "/") };
    if (settings[\modelPath].isNil) { settings[\modelPath] = scratchRoot +/+ "no-board-model" };
    settings.keysValuesDo({ arg key, value;
        var setter = (key.asString ++ "_").asSymbol;
        if (Engine_Strata.respondsTo(setter).not) { Error("Engine_Strata has no classvar " ++ key).throw };
        saved.add([key, Engine_Strata.perform(key)]);
        Engine_Strata.perform(setter, value);
    });
    built = Engine_Strata.new(target, { done.test = true; done.signal });
    awaitReply.(done, 30);
    awaitSync.("an engine built");
    saved.do({ arg pair; Engine_Strata.perform((pair[0].asString ++ "_").asSymbol, pair[1]) });
    takeCommands.(built);
    built
};

// A second engine instance on the same server, in a context of its own
// (silent, freed at the end of the run), writing below the check's temp
// dir. Its polls are the first engine's (CronePollRegistry keeps one poll
// per name), so its reports arrive as that engine's. Drive it with
// h.commandTo(engine, \name, ...) and free it with h.freeEngine(engine).
var extraContexts = List.new;
var startEngine = { arg settings;
    var target = CroneAudioContext.new(server), built;
    target.out_b = Bus.audio(server, 2);  // keep it silent
    awaitSync.("a context for a new engine");
    extraContexts.add(target);
    built = buildEngine.(target, settings);
    built.scratchDir = scratchRoot +/+ ("engine" ++ extraContexts.size) +/+ "scratch/";
    built
};

// Free an engine (once). Freeing another engine than h.engine gives the
// OSCdefs back to h.engine's commands.
var freedEngines = IdentitySet.new;
var freeEngine = { arg target;
    if (freedEngines.includes(target).not) { freedEngines.add(target); target.free };
    if (target !== engine and: { freedEngines.includes(engine).not }) {
        engineCommands[engine].keysValuesDo({ arg name, entry; OSCdef(name, entry[0], entry[1]) });
    };
};

// The voice, grain and mod synths running in an engine's context
var voiceNodesLeft = { arg target, stage;
    synthNames.(target.context.xg, stage).select({ arg name; engineVoiceDefs.includes(name) })
};

// Every note synth an engine's notes area tracks for a voice (3.5): each
// extra slot's synth (live or releasing) and its cutting synth
var noteSynthsTracked = { arg target, voice;
    var slots = target.areaState[\notes] !? { arg state; state[\slots] !? { arg each; each[voice] } };
    (slots ? []).reject(_.isNil).collect({ arg record; [record[\synth], record[\cutting]] }).flatten.reject(_.isNil)
};

// The extra slots a notes area still holds something in, as [voice, slot]
// (a state but empty, a synth or a cutting synth)
var noteRecordsLeft = { arg target;
    var slots = target.areaState[\notes] !? { arg state; state[\slots] }, left = List.new;
    (slots ? []).do({ arg records, voice;
        records.do({ arg record, slot;
            if ((slot > 0) and: { record.notNil } and: { (record[\state] ? \empty) != \empty
                or: { record[\synth].notNil } or: { record[\cutting].notNil } }) { left.add([voice, slot]) };
        });
    });
    left.asArray
};

// What reaches the server's NetAddr while body runs (3.5): one entry per
// call of the real address (a message, or a bundle as the engine's
// makeBundle or sendToSynth sends it: its messages), so a check can tell
// whether the engine sent messages in one bundle. The server's address is a
// forwarding stand-in for the duration (everything still goes out), so body
// must not wait on the server (no sync: its replies would not match the
// stand-in); the real one comes back however body ends.
var wireUnits = { arg body;
    var real = server.addr, units = List.new, standIn;
    standIn = (addr: real.addr, port: real.port, hostname: real.hostname, socket: real.socket, isLocal: real.isLocal,
        hasBundle: false,
        sendMsg: { arg self ... msg; units.add([msg]); real.sendMsg(*msg) },
        sendBundle: { arg self, time ... msgs; units.add(msgs); real.sendBundle(time, *msgs) },
        sendClumpedBundles: { arg self, time ... msgs; units.add(msgs); real.sendClumpedBundles(time, *msgs) },
        sendRaw: { arg self, raw; units.add([raw]); real.sendRaw(raw) });
    server.addr = standIn;
    body.protect({ server.addr = real });
    units.asArray
};

// Withhold one matching datagram while its other commands and replies
// keep using the private server. A fixture can inspect the real aftermath.
var dropPacket = { arg matches, body;
    var real = server.addr, dropped = false, send;
    send = { arg msgs, forward;
        if (dropped.not and: { matches.value(msgs) }) { dropped = true } { forward.value };
    };
    server.addr = (addr: real.addr, port: real.port, hostname: real.hostname, socket: real.socket, isLocal: real.isLocal,
        hasBundle: false,
        sendMsg: { arg self ... msg; send.([msg], { real.sendMsg(*msg) }) },
        sendBundle: { arg self, time ... msgs; send.(msgs, { real.sendBundle(time, *msgs) }) },
        sendClumpedBundles: { arg self, time ... msgs; send.(msgs, { real.sendClumpedBundles(time, *msgs) }) },
        sendRaw: { arg self, raw; real.sendRaw(raw) });
    body.protect({ server.addr = real });
    dropped
};

// Whether the note synths an engine's server runs (every voice and grain
// SynthDef synth in its context but the voices' own: live, releasing,
// fading or cutting) are exactly those its notes area's slots hold, and no
// synth is held by two slot fields (3.5). Read at once from one
// /g_queryTree: [agree, server IDs, slot IDs, synths held twice]
var noteNodesAgree = { arg target;
    var own = IdentitySet.new, slotIDs = List.new, nodes, serverIDs, twice;
    target = target ? engine;
    target.numVoices.do({ arg voice;
        [target.voiceKey(voice), target.grainKey(voice), target.modKey(voice)].do({ arg key;
            target.synths[key] !? { arg synth; own.add(synth.nodeID) } });
        (target.releasingSynths[voice].values.asArray ++ target.fadingSynths[voice].asArray
            ++ target.cuttingSynths[voice].asArray).do({ arg synth; own.add(synth.nodeID) });
    });
    nodes = synthNodes.(target.context.xg);
    (target.areaState[\notes] !? { arg state; state[\slots] } ? []).do({ arg records;
        records.copyToEnd(1).do({ arg record; [record[\synth], record[\cutting]].do({ arg synth; synth !? { slotIDs.add(synth.nodeID) } }) });
    });
    serverIDs = nodes.select({ arg node; engineVoiceDefs.includes(node[\def]) and: { node[\def] != \strataMod }
        and: { own.includes(node[\id]).not } }).collect({ arg node; node[\id] });
    twice = slotIDs.select({ arg id; slotIDs.occurrencesOf(id) > 1 }).asSet.asArray;
    [(serverIDs.asSet == slotIDs.asSet) and: { twice.isEmpty }, serverIDs.asArray.sort, slotIDs.asArray.sort, twice]
};

// Stop every voice of an engine (h.engine by default) and put it back on its
// synth source, then cut what still releases or fades, its note synths
// included (a mod synth, which has no kill fade, is freed), and wait until
// none of its voice, grain or mod synths is left. Each area ends with this.
var stopAllVoices = { arg target;
    var left, deadline;
    target = target ? engine;
    target.numVoices.do({ arg voice;
        commandTo.(target, \voiceOff, voice);
        commandTo.(target, \setGrainSource, voice, 0);
    });
    teardownSync.("stop voices, after voiceOff and source reset");
    target.numVoices.do({ arg voice;
        (target.releasingSynths[voice].values.asArray ++ target.fadingSynths[voice].asArray
            ++ target.cuttingSynths[voice].asArray ++ noteSynthsTracked.(target, voice)).do({ arg synth;
            if (synth.isPlaying) {
                if (synth.defName.asSymbol == \strataMod) { target.sendToSynth(synth.freeMsg) } { target.cutSynth(synth) };
            };
        });
    });
    deadline = Main.elapsedTime + 3;
    left = voiceNodesLeft.(target, "stop voices, inspect remaining nodes");
    while { left.notEmpty and: { Main.elapsedTime < deadline } } {
        0.05.wait;
        left = voiceNodesLeft.(target, "stop voices, inspect remaining nodes");
    };
    if (left.notEmpty) { Error("% teardown: stop voices left %".format(running ? "engine", left)).throw };
};

// Every voice started as the engine check always has: voice 7 (engine voice
// 6) on buffer slot 4 (source 4, index 3), the others on their synths, at
// 100 Hz + the voice index, amp 0.2, pan 0, grain size 0.1, density 10,
// pitch 1
var startAllVoices = {
    command.(\setGrainSource, 6, 4);
    awaitSync.("startAllVoices: voice 7 on slot 4");
    engine.numVoices.do({ arg voice;
        command.(\voiceOn, voice, 100.0 + voice, 0.2, 0.0, 0.1, 10.0, 1.0);
    });
    awaitSync.("startAllVoices: every voice on");
};

// Put polls back into norns' CronePollRegistry, the very objects, each under
// its name and index, and start those marked running (entries: [poll,
// running] pairs). The registry has no method for it: register always makes
// a new CronePoll, never started, and an engine built after it
// (h.startEngine) gets that copy, so its reports never arrive (#652). So
// this writes the registry's two class variables, polls and pollNames, as
// register does, after removing what holds the names now. It never takes
// another poll's index: register numbers a new poll by the registry's size,
// so after a removal a later poll can hold a put-back poll's index. Then the
// check fails, naming both polls and the index, the other poll keeps its
// index, and the poll goes back under its name only.
var putBackPolls = { arg entries;
    var slots = CronePollRegistry.classVars, slot = { arg name; slots[CronePollRegistry.classVarNames.indexOf(name)] };
    var byName = slot.(\polls), byIndex = slot.(\pollNames);
    entries.do({ arg entry; CronePollRegistry.remove(entry[0].name) });
    entries.do({ arg entry;
        var poll = entry[0], holder = byIndex[poll.index];
        byName[poll.name] = poll;
        if (holder.isNil or: { holder == poll.name }) { byIndex[poll.index] = poll.name } {
            check.(false, "putBackPolls: poll % goes back at index %, which poll % holds: % keeps it, % goes back under its name only (#652)".format(
                poll.name, poll.index, holder, holder, poll.name));
        };
    });
    entries.do({ arg entry; if (entry[1]) { entry[0].start } });
};
// h.engine's polls as the runner leaves them for the areas: one [poll,
// running] pair per poll name the engine registered, noted once the engine
// is built and its polls started (again by replaceEngine). After each area
// the registry must hold those very objects, running or not as noted (#652)
var enginePolls = [];
var noteEnginePolls = {
    enginePolls = engine.pollNames.asArray.sort.collect({ arg name;
        var poll = CronePollRegistry.getPollFromName(name);
        [poll, poll.instVarAt(\isRunning) == true]
    });
};
// the names of h.engine's polls the registry no longer holds as noted
var pollsMoved = {
    enginePolls.reject({ arg entry;
        var poll = entry[0];
        (CronePollRegistry.getPollFromName(poll.name) === poll) and: { CronePollRegistry.getPollFromIndex(poll.index) === poll }
            and: { (poll.instVarAt(\isRunning) == true) == entry[1] }
    }).collect({ arg entry; entry[0].name })
};

// The bookkeeping sweep (#943, design section 6): seven conditions on an
// engine's records, read after every area (finishArea) from sclang's own
// state alone: no wait, no server round trip, no message. Each is [its
// line, a function of the engine giving what breaks it (slots, effects,
// places, paths), or nil while it holds]
// Each slot of an engine that broken (a function of the slot) picks, as
// "slots [...]", or nil when none does
var slotsWhere = { arg target, broken;
    var slots = (0 .. target.numBuffers - 1).select(broken);
    if (slots.isEmpty) { nil } { "slots %".format(slots) }
};
var sweepConditions = [
    // #261: slotRecording reads stopReplies, so one left set alone keeps
    // the slot recording with nothing recording
    ["a stop reply without a stopping replace take", { arg target;
        var takes = target.areaState[\record][\takes];
        slotsWhere.(target, { arg slot; var take = takes[slot];
            target.stopReplies[slot].notNil and: { take.isNil or: { take[\stopping] != true } or: { take[\kind] != \replace } } })
    }],
    // a record synth is its take's (a take with none is ending: takeEnding)
    ["a record synth that is not its take's", { arg target;
        var takes = target.areaState[\record][\takes];
        slotsWhere.(target, { arg slot; var synth = target.recordSynths[slot];
            synth.notNil and: { takes[slot].isNil or: { takes[slot][\synth] !== synth } } })
    }],
    // running (not bypassed, no free pending, its synth), fading (bypassed,
    // its free pending, its synth) or freed (bypassed, neither)
    ["an effect's bypass, pending free and synth that are no legal triple", { arg target;
        var state = target.areaState[\effects], legal = [[false, false, true], [true, true, true], [true, false, false]];
        var triples = [\delay, \reverb].collect({ arg key;
            [key, [state[\bypassed][key], state[\pendingFrees][key].notNil, target.synths[key].notNil]] });
        triples = triples.reject({ arg pair; legal.any({ arg each; each == pair[1] }) });
        if (triples.isEmpty) { nil } { "effects and their [bypassed, pending free, synth] %".format(triples) }
    }],
    // 12872c74: a place whose synth is not watched (one that never started,
    // or whose end was handled) never ends, so its LFO or route is stuck
    ["an LFO or route place whose synth is not in nodeChannels", { arg target;
        var unwatched = { arg places, channels;
            (0 .. places.size - 1).select({ arg index;
                places[index].notNil and: { channels.includesKey(places[index][\synth]).not } }) };
        var modulation = target.areaState[\modulation], envelopes = target.areaState[\envelopes];
        var lfos = unwatched.(modulation[\lfos], modulation[\nodeChannels]);
        var routes = unwatched.(envelopes[\routes], envelopes[\nodeChannels]);
        if (lfos.isEmpty and: { routes.isEmpty }) { nil } { "LFOs %, routes %".format(lfos, routes) }
    }],
    // every write ends: its generation goes, its rename ends, and the mover
    // has acknowledged every rename it was given
    ["a write generation, a rename or a mover's rename left", { arg target;
        var mover = target.areaState[\waveform][\mover], pending = if (mover.isNil) { 0 } { mover[\pending] };
        if (target.writeGenerations.isEmpty and: { target.pathRenames.isEmpty } and: { pending == 0 }) { nil } {
            "generations %, renames %, the mover's pending %".format(target.writeGenerations.keys.asArray,
                target.pathRenames.keys.asArray, pending)
        }
    }],
    // what the periodic poll repeats is the slot's length once no take is
    // live (a playable take's arming announces only after its peaks)
    ["an announced length that is not the slot's, with no take live", { arg target;
        var takes = target.areaState[\record][\takes], announced = target.areaState[\buffers][\announced];
        slotsWhere.(target, { arg slot; takes[slot].isNil and: { target.slotRecording(slot).not }
            and: { announced[slot] != target.bufferStateSeconds(slot) } })
    }],
    // #1019: a start the server never confirmed is judged by its own timer
    // startConfirmWait after it (watchStart), and every record forgets it
    // then; one still unconfirmed past twice that is one no timer judged
    // (the second startConfirmWait: the timer's wake and its sync, a
    // backstop only)
    ["a start unconfirmed past twice startConfirmWait", { arg target;
        var now = Main.elapsedTime, limit = 2 * target.startConfirmWait;
        var old = target.unconfirmedStarts.values.select({ arg since; (now - since) > limit });
        if (old.isEmpty) { nil } { "% starts, the oldest % s".format(old.size, (now - old.minItem).round(0.01)) }
    }]
];
// The sweep's lines for an engine, one a broken condition, in the order
// above: "Strata invariant broken: <which> (<what breaks it>; after area
// <name>)", the line run_engine_check.sh fails on, as warnInvariant's
var sweepLines = { arg target, area;
    sweepConditions.collect({ arg condition;
        condition[1].(target) !? { arg broken; "Strata invariant broken: % (%; after area %)".format(condition[0], broken, area) }
    }).reject(_.isNil)
};
// The sweep after an area: each broken condition's line, and a failure
var sweepBookkeeping = { arg area;
    sweepLines.(engine, area).do({ arg line; failures = failures + 1; line.postln });
};
// The paced groups' retry (#1373), checked once before the areas: a
// /synced acknowledges only the commands that reached scsynth before its
// /sync, so a group whose bundle is lost on its way out must not pass on
// the reply to a lone /sync. Each case loses the group's first bundle (a
// stand-in for the server's address, as wireUnits swaps it in, drops it, as
// a full receive queue at scsynth's socket would) and reads what the
// commands should have done: a group of the batches' own allocations and
// zeroing, and one of their frees, each sent again whole; and a group
// holding a command that is not safe to send twice, which fails, naming its
// stage, and is never acknowledged. And a group whose first reply is only
// late, not lost (the check holds every /synced of the group's /sync back
// in sclang's receive function, as the performance area's sync check
// withholds one, and hands them on only once the second copy has gone out,
// the retry 0.2 s after the send: late by construction, whatever the
// machine's speed): its second copy goes out, and when the first copy's
// /synced left scsynth before that copy arrived (sclang slow to read it),
// the second copy's /b_alloc would still be running at the next step, a
// zeroed buffer swapped in under a probe. So the group is done only once
// one more /sync, sent after the second copy, is answered: scsynth answers
// it only after every command that arrived before it
var checkPacedGroups = {
    var real = server.addr, dropped = 0, bus = Bus.control(server, 1), buffer, bufnum, messages, answered, lost, frames, before;
    var sends = List.new, held, later, dispatcher = OSCFunc.defaultDispatcher, mark, groupSync, kept = List.new, released = false, start;
    var losingFirst = { arg body;
        dropped = 0;
        server.addr = (addr: real.addr, port: real.port, hostname: real.hostname, socket: real.socket, isLocal: real.isLocal,
            hasBundle: false,
            sendMsg: { arg self ... msg; real.sendMsg(*msg) },
            sendBundle: { arg self, time ... msgs; if (dropped == 0) { dropped = 1 } { real.sendBundle(time, *msgs) } },
            sendClumpedBundles: { arg self, time ... msgs; if (dropped == 0) { dropped = 1 } { real.sendClumpedBundles(time, *msgs) } },
            sendRaw: { arg self, raw; real.sendRaw(raw) });
        body.protect({ server.addr = real });
    };
    // every /synced of the first /sync above `mark` (the group's own:
    // awaitSync takes the next UniqueID) kept back until the second copy
    // has gone out, then handed on together (one that comes later passes
    // at once); any other reply passes (`real`: server.addr is the
    // stand-in while the group runs). A retry that never sends the second
    // copy never hears a reply: the group gives up after 5 s and fails
    var lateReplies = { arg msg, time, addr, port;
        if ((addr == real) and: { released.not } and: { msg[0] == '/synced' } and: { msg[1] > mark }
            and: { groupSync.isNil or: { msg[1] == groupSync } }) {
            groupSync = msg[1];
            kept.add([msg, time, addr, port]);
        } { dispatcher.value(msg, time, addr, port) }
    };
    var handOn = { released = true; kept.do({ arg each; dispatcher.value(*each) }); kept.clear; nil };
    // sends records what goes out: \bundle, or a lone message's path; the
    // kept replies handed on just after the second bundle
    var recordingSends = { arg body;
        sends.clear;
        server.addr = (addr: real.addr, port: real.port, hostname: real.hostname, socket: real.socket, isLocal: real.isLocal,
            hasBundle: false,
            sendMsg: { arg self ... msg; sends.add(msg[0].asSymbol); real.sendMsg(*msg) },
            sendBundle: { arg self, time ... msgs;
                sends.add(\bundle); real.sendBundle(time, *msgs);
                if (sends.occurrencesOf(\bundle) == 2) { SystemClock.sched(0, handOn) } },
            sendClumpedBundles: { arg self, time ... msgs; real.sendClumpedBundles(time, *msgs) },
            sendRaw: { arg self, raw; real.sendRaw(raw) });
        body.protect({ server.addr = real });
    };
    // a buffer's frames as the server holds them (/b_query), -1 without a reply
    var framesOf = { arg number;
        var condition = Condition(false), reply;
        OSCFunc({ arg msg; reply = msg; condition.test = true; condition.signal }, '/b_info', server.addr, argTemplate: [number]).oneShot;
        server.sendMsg('/b_query', number);
        if (awaitReply.(condition)) { reply[2] } { -1 }
    };
    var run = { arg stage;
        lost = nil;
        losingFirst.({ answered = pacedGroup.(stage, messages, { arg line; lost = line }) });
    };
    // Keep the actual group alive in place of a lost /n_free. Its parent's
    // tree still answers. The batch must stop before reusing its buses.
    {
        var group = Group.head(server.defaultGroup), error;
        awaitSync.("group-free fixture ready");
        losingFirst.({
            try { freeCheckedGroup.(group, "group-free fixture") } { arg problem; error = problem.errorString };
        });
        check.((dropped == 1) and: { error.notNil } and: { error.contains("group-free fixture") } and: { error.contains("still present") },
            "paced groups: a lost group free is detected on the server (#1355; %)".format(error));
        group.free; teardownSync.("group-free fixture cleanup");
    }.value;
    bus.set(1); awaitSync.("paced groups: the check's bus set to 1");
    messages = server.makeBundle(false, { buffer = Buffer.alloc(server, 64, 1); bus.setAll(0) });
    bufnum = buffer.bufnum;
    run.("paced groups: an allocation and a zeroing");
    frames = framesOf.(bufnum);
    check.((dropped == 1) and: { answered == true } and: { lost.isNil } and: { frames == 64 } and: { readBusValue.(bus) == 0 },
        "paced groups: a group of allocations and zeroing whose bundle is lost is sent again whole, so its commands ran (#1373; bundles lost %, acknowledged %, %; frames %, the bus %)".format(
            dropped, answered, lost, frames, readBusValue.(bus)));
    buffer.free; buffer = Buffer.alloc(server, 64, 1); bufnum = buffer.bufnum;
    awaitSync.("paced groups: a buffer to free allocated");
    before = framesOf.(bufnum);
    messages = server.makeBundle(false, { buffer.free });
    run.("paced groups: a free");
    frames = framesOf.(bufnum);
    check.((before == 64) and: { dropped == 1 } and: { answered == true } and: { lost.isNil } and: { frames == 0 },
        "paced groups: a group of frees whose bundle is lost is sent again whole, so its commands ran (#1373; frames before %, bundles lost %, acknowledged %, %; frames after %)".format(
            before, dropped, answered, lost, frames));
    messages = [['/g_new', server.nextNodeID, 1, 1]];
    run.("paced groups: a group that is not safe to send twice");
    check.((dropped == 1) and: { answered == false } and: { lost.notNil }
        and: { lost.contains("paced groups: a group that is not safe to send twice") } and: { lost.contains("/g_new") },
        "paced groups: a group whose commands are not safe to send twice, its bundle lost, fails with a line naming its stage and is never acknowledged (#1373; bundles lost %, acknowledged %, %)".format(
            dropped, answered, lost));
    buffer = Buffer.alloc(server, 64, 1); bufnum = buffer.bufnum;
    awaitSync.("paced groups: a group's buffer allocated");
    messages = [['/b_alloc', bufnum, 64, 1]];
    lost = nil; held = retrySeconds; retrySeconds = 0.2; mark = UniqueID.id; start = Main.elapsedTime;
    thisProcess.replaceOSCRecvFunc(dispatcher, lateReplies);
    protect {
        recordingSends.({ answered = pacedGroup.("paced groups: a group whose first reply is late", messages, { arg line; lost = line }) });
    } { thisProcess.replaceOSCRecvFunc(lateReplies, dispatcher); retrySeconds = held; released = true; kept.clear };
    // what went out after the second copy, before the group was done
    later = sends.copyRange((sends.indexOf(\bundle) ? 0) + 1, sends.size - 1);
    later = later.copyRange((later.indexOf(\bundle) ? (later.size - 1)) + 1, later.size - 1);
    check.((sends.occurrencesOf(\bundle) == 2) and: { answered == true } and: { lost.isNil } and: { later.includes('/sync') },
        "paced groups: a group whose first reply is late is sent again, and is done only once a /sync sent after its second copy is answered (#1373; sent %, acknowledged %, %; done after % s, its first reply held until the second copy went out)".format(
            sends.asArray, answered, lost, (Main.elapsedTime - start).round(0.01)));
    buffer.free;
    awaitSync.("paced groups: the check's buffers freed");
    bus.free;
};

// The sweep's own check, once before the areas, on h.engine as built: it
// holds there; each condition broken on purpose (the records set by hand,
// then put back, with no yield between, so no reply or timer meets them)
// shows its line and no other; a legal neighbor of each shows none
var checkSweep = {
    var state = { arg name; engine.areaState[name] }, takes = state.(\record)[\takes], effects = state.(\effects);
    var stand = Object.new, mover = state.(\waveform)[\mover], announced = state.(\buffers)[\announced];
    var reverb = engine.synths[\reverb], length = announced[3];
    var lines = { sweepLines.(engine, "the sweep's own check") };
    // (a check's own line never quotes the prefix: run_engine_check.sh
    // would fail on it, so the lines got are shown without it)
    var prefix = "Strata invariant broken: ", built = lines.value;
    var shown = { arg got; got.collect({ arg line; if (line.beginsWith(prefix)) { line.drop(prefix.size) } { line } }) };
    var shows = { arg which, label, set, unset;
        var got;
        set.value; got = lines.value; unset.value;
        check.(if (which.isNil) { got.isEmpty } {
            (got.size == 1) and: { got[0].beginsWith(prefix ++ sweepConditions[which][0] ++ " (") } },
            "sweep: %: % (got %)".format(label, if (which.isNil) { "no line" } { "its line, and no other" }, shown.(got)));
    };
    check.(built.isEmpty, "sweep: every condition holds on an engine as built (got %)".format(shown.(built)));
    shows.(0, "a stop reply with no take", { engine.stopReplies[0] = 1 }, { engine.stopReplies[0] = nil });
    shows.(0, "a stop reply with a stopping playable take", {
        engine.stopReplies[0] = 1; takes[0] = (stopping: true, kind: \playable) }, {
        engine.stopReplies[0] = nil; takes[0] = nil });
    shows.(nil, "a stop reply with a stopping replace take", {
        engine.stopReplies[0] = 1; takes[0] = (stopping: true, kind: \replace) }, {
        engine.stopReplies[0] = nil; takes[0] = nil });
    shows.(1, "a record synth with no take", { engine.recordSynths[1] = stand }, { engine.recordSynths[1] = nil });
    shows.(1, "a record synth another take's", {
        engine.recordSynths[1] = stand; takes[1] = (synth: Object.new) }, { engine.recordSynths[1] = nil; takes[1] = nil });
    shows.(nil, "a record synth its take's", {
        engine.recordSynths[1] = stand; takes[1] = (synth: stand) }, { engine.recordSynths[1] = nil; takes[1] = nil });
    shows.(2, "a bypassed delay with its synth and no pending free", {
        effects[\bypassed][\delay] = true }, { effects[\bypassed][\delay] = false });
    shows.(2, "a running reverb with no synth", {
        engine.synths[\reverb] = nil }, { engine.synths[\reverb] = reverb });
    shows.(nil, "a bypassed delay whose free is pending", {
        effects[\bypassed][\delay] = true; effects[\pendingFrees][\delay] = stand }, {
        effects[\bypassed][\delay] = false; effects[\pendingFrees].removeAt(\delay) });
    shows.(3, "an LFO place whose synth is not in nodeChannels", {
        state.(\modulation)[\lfos][2] = (synth: stand) }, { state.(\modulation)[\lfos][2] = nil });
    shows.(3, "a route place whose synth is not in nodeChannels", {
        state.(\envelopes)[\routes][5] = (synth: stand) }, { state.(\envelopes)[\routes][5] = nil });
    shows.(nil, "an LFO and a route place whose synths are in nodeChannels", {
        state.(\modulation)[\lfos][2] = (synth: stand); state.(\modulation)[\nodeChannels][stand] = 0;
        state.(\envelopes)[\routes][5] = (synth: stand); state.(\envelopes)[\nodeChannels][stand] = 0 }, {
        state.(\modulation)[\lfos][2] = nil; state.(\modulation)[\nodeChannels].removeAt(stand);
        state.(\envelopes)[\routes][5] = nil; state.(\envelopes)[\nodeChannels].removeAt(stand) });
    shows.(4, "a write generation left", { engine.writeGenerations["/sweep"] = 1 }, { engine.writeGenerations.removeAt("/sweep") });
    shows.(4, "a rename left", { engine.pathRenames["/sweep"] = 1 }, { engine.pathRenames.removeAt("/sweep") });
    shows.(4, "a mover's rename left", {
        state.(\waveform)[\mover] = (mover ?? { () }).copy.put(\pending, 1) }, { state.(\waveform)[\mover] = mover });
    shows.(5, "an announced length that is not the slot's", {
        announced[3] = length + 1 }, { announced[3] = length });
    shows.(nil, "an announced length apart from the slot's while its take is live", {
        announced[3] = length + 1; takes[3] = (stopping: false) }, { announced[3] = length; takes[3] = nil });
    shows.(6, "a start unconfirmed for 10 s", {
        engine.unconfirmedStarts[stand] = Main.elapsedTime - 10 }, { engine.unconfirmedStarts.removeAt(stand) });
    shows.(nil, "a start unconfirmed for startConfirmWait", {
        engine.unconfirmedStarts[stand] = Main.elapsedTime - engine.startConfirmWait }, { engine.unconfirmedStarts.removeAt(stand) });
};

// After each area: the engine's records sweep clean (sweepBookkeeping, on
// the state the area left), nothing of a voice is left running, h.engine's polls are
// in norns' poll registry as the runner left them (an area that moved them
// is named, and they are put back, so the next area starts as every area
// does), every voice is on its own type, every slot is empty
var finishArea = { arg name, seconds;
    var left = voiceNodesLeft.(engine, "inspect nodes after area"), keys = engine.synths.keys.reject({ arg key; engine.effectKeys.includes(key) });
    var notes = noteRecordsLeft.(engine);
    var message = "%: leaves no voice, grain or mod synth running".format(name), moved = pollsMoved.value;
    // the engine's records as the area left them (#943)
    sweepBookkeeping.(name);
    if (left.notEmpty or: { keys.notEmpty }) { message = message ++ " (left: %, tracked: %)".format(left, keys) };
    check.(left.isEmpty and: { keys.isEmpty }, message);
    // (3.5) every extra note slot empty: no note record left behind
    check.(notes.isEmpty, "%: leaves no note in a slot%".format(name, if (notes.isEmpty) { "" } { " (voice and slot: %)".format(notes) }));
    if (left.notEmpty or: { keys.notEmpty } or: { notes.notEmpty }) { stopAllVoices.value };
    check.(moved.isEmpty, "%: leaves h.engine's polls in norns' poll registry, the same objects at their indices, running as before%".format(
        name, if (moved.isEmpty) { "" } { " (moved: %)".format(moved) }));
    if (moved.notEmpty) { putBackPolls.(enginePolls) };
    // (3.8) every voice back on its own type (each stopped by now), so no
    // area leaves a voice on another type for the next
    engine.numVoices.do({ arg voice; command.(\setVoiceType, voice, voice) });
    engine.numBuffers.do({ arg slot; command.(\clearBuffer, slot) });
    teardownSync.("clear slots after area");
    ("area %: % s".format(name, seconds.round(0.1))).postln;
};

// Everything from here to the end of the file runs only when the areas and the
// port are valid (#485); it is not indented, to keep the lines as they were.
if (startFailed.not) {
server.addr = NetAddr("127.0.0.1", scPort);
("scsynth port: %".format(scPort)).postln;
("engine check areas: %".format(areas.join(", "))).postln;
server.options.numInputBusChannels = 2;
// norns' real-time memory pool: Crone.sc boots Server.local without setting
// memSize, so scsynth gets the ServerOptions default of 8192 KB. Set it
// explicitly so the worst-case memory check measures norns' budget.
server.options.memSize = 8192;
// Whatever hangs (a wait on a server that went away), the check ends:
// a failed run after `deadline` s (3870 by default; CI's shards pass a timeout of 570, so 540, inside their 600 s)
SystemClock.sched(deadline, {
    ("FAIL engine check did not finish within % s".format(deadline)).postln;
    ("ENGINE CHECK FAILED: timed out after % failures".format(failures)).postln;
    server.quit;
    SystemClock.sched(1, { 1.exit });
    nil
});
// The check itself: runs once the server has booted (and is the function
// waitForBoot is given below)
runChecks = {
    var exitCode, defaultScratchDir, workDir = "STRATA_CHECK_TMPDIR".getenv;
    booted = true;
    // the server's PID for run_engine_check.sh, which stops this scsynth if
    // it outlives sclang (a crash, #152)
    if (workDir.notNil and: { workDir.size > 0 } and: { server.pid.notNil }) {
        try { File.use(workDir +/+ "scsynth.pid", "w", { arg file; file.write(server.pid.asString ++ "\n") }) };
    };
    try {
        CroneDefs.sendDefs(server);
        // Check-only helpers: a test tone (written into the input bus) and a
        // peak meter on a stereo bus (reset with t_reset, read from a control bus)
        SynthDef(\strataCheckTone, { arg out; Out.ar(out, SinOsc.ar(440, 0, 0.5) ! 2) }).add;
        SynthDef(\strataCheckPeak, { arg in, out, t_reset = 0;
            Out.kr(out, A2K.kr(Peak.ar(In.ar(in, 2).abs.sum, t_reset)));
        }).add;
        // ... a sine of any frequency, and the largest sample-to-sample step
        // of a bus's left channel since the last t_reset
        SynthDef(\strataCheckSine, { arg out, freq = 1000; Out.ar(out, SinOsc.ar(freq, 0, 0.5) ! 2) }).add;
        SynthDef(\strataCheckStep, { arg in, out, t_reset = 0;
            var sig = In.ar(in, 2)[0];
            Out.kr(out, A2K.kr(Peak.ar((sig - Delay1.ar(sig)).abs, t_reset)));
        }).add;
        // ... and a real-time memory probe: a delay line of 65536 floats
        // (256 KB) taken from the real-time pool; it passes 1 through, or
        // reads 0 if the allocation failed
        SynthDef(\strataCheckMemProbe, { arg out; Out.kr(out, A2K.kr(DelayN.ar(DC.ar(1), 1.0, 0.01))) }).add;
        // The small allocation probes report which graphs fit in the pool.
        SynthDef(\strataCheckPoolProbe, { arg out;
            var padding = NamedControl.kr(\padding, 0 ! 240);
            Out.kr(out, DC.kr(1) + (padding[0] * 0));
        }).add;
        // ... the peak of each channel of a stereo bus since the last
        // t_reset; 1 once a NaN or inf (CheckBadValues codes 1 and 2; 3 is a
        // denormal) has reached a stereo bus since the last t_reset; and 50
        // ms of inf (left, a float overflow: log(0) does not give -inf in
        // scsynth) and NaN (right), after which it frees itself
        SynthDef(\strataCheckChannelPeaks, { arg in, out, t_reset = 0;
            Out.kr(out, A2K.kr(Peak.ar(In.ar(in, 2).abs, t_reset)));
        }).add;
        SynthDef(\strataCheckBadValues, { arg in, out, t_reset = 0;
            var codes = CheckBadValues.ar(In.ar(in, 2), 0, 0);
            Out.kr(out, A2K.kr(Peak.ar(((codes > 0.5) * (codes < 2.5)).sum, t_reset)));
        }).add;
        // ... the RMS of a stereo bus over about the last 1.5 s (a 10 s 60 dB lag of the mean square)
        SynthDef(\strataCheckRms, { arg in, out;
            Out.kr(out, A2K.kr(Lag.ar(In.ar(in, 2).squared.sum * 0.5, 10).sqrt));
        }).add;
        SynthDef(\strataCheckBadSource, { arg out, big = 1e30;
            var infinite = DC.ar(big) * big;
            Line.kr(0, 0, 0.05, doneAction: 2);
            Out.ar(out, [infinite, infinite - infinite]);
        }).add;
        // ... the largest difference and level of two stereo buses since the
        // last t_reset, and of two mono buffers read sample for sample: audio
        // comparisons run on the server, one number back to sclang (#131)
        SynthDef(\strataCheckBusDiff, { arg a, b, out, t_reset = 0;
            var x = In.ar(a, 2), y = In.ar(b, 2);
            Out.kr(out, [A2K.kr(Peak.ar((x - y).abs.sum, t_reset)), A2K.kr(Peak.ar(x.abs.sum, t_reset))]);
        }).add;
        // (offsetB: frames bufB is read ahead of bufA)
        SynthDef(\strataCheckBufDiff, { arg bufA, bufB, frames, out, t_reset = 0, offsetB = 0;
            var phase = Phasor.ar(0, 1, 0, frames.max(1));
            var x = BufRd.ar(1, bufA, phase, 0, 1), y = BufRd.ar(1, bufB, phase + offsetB, 0, 1);
            Out.kr(out, [A2K.kr(Peak.ar((x - y).abs, t_reset)), A2K.kr(Peak.ar(x.abs, t_reset))]);
        }).add;
        setupSync.("the check's defs");
        context = CroneAudioContext.new(server);
        context.out_b = Bus.audio(server, 2);  // keep the check silent
        setupSync.("the check's context");

        // Polls send to Crone.remoteAddr (matron on norns); capture them here
        Crone.remoteAddr = NetAddr.localAddr;
        OSCFunc({ arg msg;
            var values = pollValueLists[msg[1]];
            pollMessages.add(msg);
            if (values.isNil) { values = List.new(pollListCapacity); pollValueLists[msg[1]] = values };
            values.add(msg[2]);
        }, '/poll/value');

        engine = buildEngine.(context);
        "compiled and allocated Engine_Strata".postln;
        readVoiceDefs.(engine);
        addDefs32.(engine);
        setupSync.("3.2's defs");
        defaultScratchDir = engine.scratchDir;
        // never write into ~/dust from the check; a nested dir also tests mkdir on demand
        engine.scratchDir = scratchRoot +/+ "nested/scratch/";
        engine.bufferStatePoll.start;
        engine.bufferLoadFailedPoll.start;
        engine.bufferSaveResultPoll.start;
        noteEnginePolls.value;

        // Test files every area may load: stereo, mono, too long, not audio
        File.mkdir(scratchRoot);
        writeTestFile.(scratchRoot +/+ "stereo.wav", 22050, 11025, [0.5, -0.25]);
        writeTestFile.(scratchRoot +/+ "mono.wav", 44100, 4410, [0.4]);
        writeTestFile.(scratchRoot +/+ "long.wav", 22050, 22050 * 17, [0.1]);
        File.use(scratchRoot +/+ "not-audio.wav", "w", { arg text; text.write("not a sound file") });

        h = (
            // values
            engine: engine, server: server, context: context, tempDir: scratchRoot, testDir: testDir,
            pollMessages: pollMessages, voiceDefs: voiceDefs, allDefs: allDefs, grainDefs: grainDefs,
            chainDefs: chainDefs, defaultScratchDir: defaultScratchDir,
            // Check-only copies of 3.2's SynthDefs (addDefs32), for
            // comparisons against 3.2's sound: control names as 3.2's
            def32: (record: \strataCheckRecord32, grainRing: \strataCheckGrainRing32, grainBuf: \strataCheckGrainBuf32),
            // ... and 3.2's voiceFilter and voiceOutput (the tail of 3.2's
            // grain synth), for a reference built around the engine's reader
            voiceFilter32: { arg self, sig, filterType, filterFreq, filterRes, filterMix;
                tail32[\voiceFilter].(sig, filterType, filterFreq, filterRes, filterMix) },
            voiceOutput32: { arg self, sig, out, mirrorOut, mirrorLevel, delaySend, reverbSend, dry;
                tail32[\voiceOutput].(sig, out, mirrorOut, mirrorLevel, delaySend, reverbSend, dry ?? { DC.kr(1) }) },
            stereoPath: scratchRoot +/+ "stereo.wav", monoPath: scratchRoot +/+ "mono.wav",
            longPath: scratchRoot +/+ "long.wav", textPath: scratchRoot +/+ "not-audio.wav",
            // helpers: each takes the Event first (h.check(condition, message))
            check: { arg self, condition, message; check.(condition, message) },
            // a check that could not measure here: its unmeasured line (#1375)
            notMeasured: { arg self, message; notMeasured.(message) },
            command: { arg self, name ... args; command.(name, *args) },
            commandTo: { arg self, target, name ... args; commandTo.(target, name, *args) },
            formatOf: { arg self, name; formatOf.(name) },
            awaitReply: { arg self, condition, timeout = 5; awaitReply.(condition, timeout) },
            // a sync that waits at most 5 s, retrying once, or a FAIL line
            // naming the area and the stage (#1348; stage: the last check's
            // line unless given; onLost takes the line instead of a FAIL)
            awaitSync: { arg self, stage, onLost; awaitSync.(stage, onLost) },
            checkedBundle: { arg self, stage, messages; checkedBundle.(stage, messages) },
            freeCheckedBuffers: { arg self, buffers, stage; freeCheckedBuffers.(buffers, stage) },
            syncCommands: { arg self, stage, body; syncCommands.(stage, body) },
            poolProbes: { arg self, parent, reserveDef;
                (testDir +/+ "engine_check/helpers/pool.scd").load.value(self, parent, reserveDef) },
            freeCheckedGroup: { arg self, group, stage; freeCheckedGroup.(group, stage) },
            measureWindows: { arg self, seconds, count, group, prepare, launch, release;
                measureWindows.(running, seconds, count, group, prepare, launch, release) },
            // the bookkeeping sweep's lines for an engine now (#943, #1019)
            sweepLines: { arg self, target, area; sweepLines.(target, area) },
            waitFor: { arg self, condition, timeout = 3; waitFor.(condition, timeout) },
            // a load into a slot (its newest unless load names one) in
            // place on target (h.engine unless given), or a FAIL line
            // naming the area (#706); then a sync
            awaitLoad: { arg self, slot, target, timeout = 5, load; awaitLoad.(slot, target, timeout, running, load) },
            // a slot's recording ended on target (h.engine unless given):
            // kept with its length set, or canceled; or a FAIL line naming
            // the area (#718); then a sync
            awaitTake: { arg self, slot, target, timeout = 5; awaitTake.(slot, target, timeout, running) },
            synthNames: { arg self, group, stage, visit, send, firstChild; synthNames.(group, stage, visit, send, firstChild) },
            synthTree: { arg self, group; synthNodes.(group) },
            voiceSynths: { arg self, voice; voiceTrio.(voice) },
            // the voice's live extra note synths (3.5: the notes area's noteSynths)
            noteSynths: { arg self, voice; engine.tryPerform(\noteSynths, voice) ? [] },
            // what reaches the server's NetAddr while body runs, call by call (3.5)
            dropPacket: { arg self, matches, body; dropPacket.(matches, body) },
            wireUnits: { arg self, body; wireUnits.(body) },
            // whether the server's note synths are the slots' (3.5)
            noteNodesAgree: { arg self, target; noteNodesAgree.(target) },
            controlFeedsAUGen: { arg self, defName, controlName; controlFeedsAUGen.(defName, controlName) },
            // a poll's values so far, oldest first (an Array of just those,
            // copied from its List's room for pollListCapacity)
            pollValues: { arg self, pollName;
                var poll = CronePollRegistry.getPollFromName(pollName);
                var values = poll !? { pollValueLists[poll.index] };
                if (values.isNil or: { values.isEmpty }) { [] } { values.array.copyRange(0, values.size - 1) }
            },
            // true once some value of the poll was within `tolerance` of
            // `target` (exclusive), tested with Signal arithmetic over all of
            // its values: no function per value, however long the run (#131)
            pollValueNear: { arg self, pollName, target, tolerance;
                var poll = CronePollRegistry.getPollFromName(pollName);
                var values = poll !? { pollValueLists[poll.index] }, size = values !? _.size ? 0, signal;
                if (size < 1) { false } {
                    signal = Signal.newClear(size).putEach((0 .. size - 1), values.array);
                    (((signal - target).abs.neg + tolerance).max(0).peak > 0)
                }
            },
            writeTestFile: { arg self, path, sampleRate, frames, values; writeTestFile.(path, sampleRate, frames, values) },
            // test sound from C primitives (#131): see repeating and the helpers after it
            repeating: { arg self, size, values; repeating.(size, values) },
            stereoOf: { arg self, left, right; stereoOf.(left, right) },
            rampSignal: { arg self, size; rampSignal.(size) },
            periodic: { arg self, period, startFrame, frames; periodic.(period, startFrame, frames) },
            noise: { arg self, size, level; noise.(size, level) },
            writePeriodicSeconds: { arg self, file, period, seconds, rate; writePeriodicSeconds.(file, period, seconds, rate) },
            sameFrames: { arg self, file, path; sameFrames.(file, path) },
            writeConstantFrames: { arg self, file, frames, values; writeConstantFrames.(file, frames, values) },
            // a buffer's samples, or one frame's first, bounded as a sync
            // (#1855: never Buffer's loadToFloatArray), or nil
            readBuffer: { arg self, buffer, frame = 0, frames = -1, stage, onLost; readBuffer.(buffer, frame, frames, stage, onLost) },
            bufferSample: { arg self, buffer, frame, stage, onLost; bufferSample.(buffer, frame, stage, onLost) },
            getControl: { arg self, synth, control; getControl.(synth, control) },
            readBusValue: { arg self, bus; readBusValue.(bus) },
            readBus: { arg self, bus; readBus.(bus) },
            measure: { arg self, probe, bus, seconds = 0.3; measure.(probe, bus, seconds) },
            probeFree: { arg self, count; probeFree.(count) },
            startEngine: { arg self, settings; startEngine.(settings) },
            teardownSync: { arg self, stage; teardownSync.(stage) },
            freeEngine: { arg self, target; freeEngine.(target) },
            // put polls taken out of norns' poll registry back, the very
            // objects ([poll, running] pairs; #652: never register copies)
            putBackPolls: { arg self, entries; putBackPolls.(entries) },
            // Free h.engine and build its replacement in the same context
            // (settings: as startEngine's; nil builds the default engine),
            // for a check that needs one engine alone on the server (the
            // memory area's high run). The areas after it run on the new one.
            replaceEngine: { arg self, settings;
                engine.bufferStatePoll.stop;
                freeEngine.(engine);
                // what norns' deinit does: the old engine's polls leave the
                // registry, which keeps a name's first poll, so the new
                // engine's are the ones registered (else the periodic
                // bufferState went on reporting the freed engine's slots)
                engine.pollNames.do({ arg name; CronePollRegistry.remove(name) });
                teardownSync.("free replaced engine");
                engine = buildEngine.(context, settings);
                addDefs32.(engine);
                awaitSync.("replaceEngine: the new engine's defs");
                engine.scratchDir = scratchRoot +/+ "nested/scratch/";
                engine.bufferStatePoll.start;
                engine.bufferLoadFailedPoll.start;
                engine.bufferSaveResultPoll.start;
                noteEnginePolls.value;
                self[\engine] = engine;
                engine
            },
            stopAllVoices: { arg self, target; stopAllVoices.(target) },
            startAllVoices: { arg self; startAllVoices.value }
        );

        checkSweep.value;
        // (not in the files area's save-restart writers, which run no batch)
        if (thisProcess.argv.first != "save-restart") { checkPacedGroups.value };
        areas.do({ arg name;
            var file = if ((name == \files) and: { thisProcess.argv.first == "save-restart" }) {
                testDir +/+ "engine_check/fixtures/save-restart.scd"
            } { areaPath.(name) };
            var area = file.load, start = Main.elapsedTime;
            running = name;
            if (area.isKindOf(Function)) {
                area.value(h);
            } {
                check.(false, "%: test/engine_check/%.scd returns the area's function".format(name, name));
            };
            finishArea.(name, Main.elapsedTime - start);
        });
        running = nil;

        engine.bufferStatePoll.stop;
        freeEngine.(engine);
        teardownSync.("free final engine");
        check.(synthNames.(context.xg, "inspect final engine nodes").size == 0, "free removes every node of the engine the areas ran on");
        // a List past its capacity grows inside the OSC handler: raise pollListCapacity
        check.(([pollMessages] ++ pollValueLists.values.asArray).every({ arg list; list.size < pollListCapacity }),
            "the poll lists never grew past pollListCapacity (% messages of %)".format(pollMessages.size, pollListCapacity));
        extraContexts.do({ arg each;
            [each.ig, each.xg, each.og].do(_.free);
            (each.in_b ++ each.amp_in_b ++ each.amp_out_b ++ each.pitch_in_b ++ [each.out_b]).do(_.free);
        });
    } { arg error;
        error.reportError;
        failures = failures + 1;
        "FAIL exception during engine check".postln;
        running !? { ("FAIL (in area %)".format(running)).postln };
    };

    // Delete only the check's own scratch folder: strata-engine-check-<stamp>-<port>
    // directly inside an absolute temp dir (#134)
    if ((scratchRoot.dirname.withoutTrailingSlash == Platform.defaultTempDir.withoutTrailingSlash)
        and: { scratchRoot.beginsWith("/") }
        and: { PathName(scratchRoot).fileName.beginsWith("strata-engine-check-") }) {
        ("rm -rf -- " ++ scratchRoot.shellQuote).systemCmd;
    } { ("strata check: left " ++ scratchRoot ++ " in place (not the check's scratch folder)").postln };
    if (failures == 0) { "ENGINE CHECK PASSED".postln; exitCode = 0 } {
        ("ENGINE CHECK FAILED: % failures".format(failures)).postln; exitCode = 1 };
    server.quit;
    1.wait;
    exitCode.exit;
};

// A failed start ends the run at once, naming the cause (#471, #472)
bootFailed = { arg message, quitServer = true;
    ("ENGINE CHECK FAILED: " ++ message).postln;
    // never quit a server this run did not start: the one on the port is another run's
    if (quitServer) { server.quit };
    SystemClock.sched(1, { 1.exit });
};
// Another server on the port would answer sclang's status request as if it
// were ours, and two checks would drive one server (#471): ask first, and
// boot only if nothing answers. A reply comes from the port itself.
portAnswered = false;
statusResponder = OSCFunc({ portAnswered = true }, '/status.reply', server.addr).oneShot;
server.addr.sendMsg("/status");
SystemClock.sched(0.5, {
    // when the status watcher first heard scsynth (hasBooted), and how long
    // the boot may take from then
    var answeredAt, bootSyncSeconds = 15;
    statusResponder.free;
    if (portAnswered) {
        bootFailed.("port % already has a server".format(scPort), false);
    } {
        // scsynth that cannot start (a port held by another program, JACK
        // not running) exits within seconds and its pid is gone: the check
        // stops then, not at its deadline (#472). A scsynth that answers
        // /status but whose boot never finishes fails bootSyncSeconds after
        // its first answer (#1865): waitForBoot runs Server's own sync
        // (doWhenBooted's before runChecks, prFinalizeBoot's and initTree's
        // in their forks), which waits for ever on a lost /synced
        SystemClock.sched(4, {
            if (booted.not) {
                if (answeredAt.isNil and: { server.hasBooted }) { answeredAt = Main.elapsedTime };
                case
                // no server of ours to quit: its pid is gone
                { server.pid.isNil } { bootFailed.("scsynth did not boot", false); nil }
                { answeredAt.notNil and: { Main.elapsedTime - answeredAt > bootSyncSeconds } } {
                    bootFailed.("the boot did not finish within % s of scsynth answering /status (waitForBoot's own syncs: a /synced lost at boot, #1865)".format(bootSyncSeconds));
                    nil
                }
                { 1 }
            } { nil }
        });
        // (waitForBoot's own limit and onFailure never take effect on
        // sclang 3.13 or 3.14.1: its doWhenBooted ignores them, so the
        // watch above is what ends a boot that fails)
        server.waitForBoot(runChecks);
    };
    nil
});
}
)
