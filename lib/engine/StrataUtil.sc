// StrataUtil.sc
// Engine_Strata's shared helpers: the synth keys, the validators,
// grainDefFor and controlPairs, warnInvariant, sendToSynth, cutSynth and
// setSynth, the SynthDef building blocks (openedGate, killFade,
// panBalance, zeroBadValues, subsonicBlock), the area registry
// (strataAreas) and the contained area phases (runAreaPhases). See
// docs/notes/engine/structure.md.

+ Engine_Strata {
    voiceKey { arg voice; ^("voice" ++ voice).asSymbol }
    grainKey { arg voice; ^("grain" ++ voice).asSymbol }
    modKey { arg voice; ^("mod" ++ voice).asSymbol }

    validVoice { arg voice;
        ^voice.isInteger and: { (voice >= 0) and: { voice < numVoices } }
    }

    validModSlot { arg slot;
        ^slot.isInteger and: { (slot >= 1) and: { slot <= numModSlots } }
    }

    validBuffer { arg index;
        ^index.isInteger and: { (index >= 0) and: { index < numBuffers } }
    }

    inputSource { ^numBuffers + 1 }

    // 3.8: the first voice source; voiceSourceFirst + j reads voice j's
    // output ring (the out rings area's), for j = 0..numVoices - 1
    voiceSourceFirst { ^numBuffers + 2 }

    // Whether a source is a voice source (another voice's output ring, or
    // the voice's own)
    voiceSource { arg source;
        ^source.isInteger and: { source.inclusivelyBetween(this.voiceSourceFirst, this.voiceSourceFirst + numVoices - 1) }
    }

    // The voice a voice source reads
    readVoiceOf { arg source; ^source - this.voiceSourceFirst }

    validSource { arg source;
        ^source.isInteger and: { (source >= 0) and: { source <= (this.voiceSourceFirst + numVoices - 1) } }
    }

    voiceRunning { arg voice;
        ^synths[this.voiceKey(voice)].notNil or: { synths[this.grainKey(voice)].notNil }
    }

    // The grain SynthDef for the voice's current source: the first of the
    // areas' grainDefs (grainDefTable) whose predicate takes the source
    grainDefFor { arg voice;
        var source = grainSource[voice];
        ^grainDefTable.detect({ arg entry; entry.key.value(source) }).value
    }

    // Key/value pairs without the pairs whose name is one of names
    pairsWithout { arg pairs, names;
        var kept = List.new;
        pairs.pairsDo({ arg name, value; if (names.includes(name.asSymbol).not) { kept.add(name).add(value) } });
        ^kept.asArray
    }

    // Key/value pairs from a Dictionary for the controls a SynthDef has
    controlPairs { arg defName, controls;
        var names = controlNameSets[defName];
        var pairs = List.new;
        controls.keysValuesDo({ arg key, value;
            if (names.includes(key)) { pairs.add(key).add(value) };
        });
        ^pairs.asArray
    }

    // A lifecycle invariant that should always hold did not: one line in
    // maiden (and a failure in test/run_engine_check.sh), never an error
    warnInvariant { arg message;
        var line = "Strata invariant broken: " ++ message;
        if (postInvariantWarning.notNil) { postInvariantWarning.value(line) } { line.warn };
    }

    // Send messages to synths that can end on the server on their own, so
    // one may have freed a moment ago, its /n_end not yet in sclang
    // (isPlaying still true): a releasing synth voiceOn re-gates (gateVoice)
    // or a fading one a switch cuts (cutSynth), whose release just ended; a
    // live synth (setSynth, releaseVoice, replaceGrainSynth), which frees
    // when its release ended just as voiceOn re-gated it (watchVoiceSynth
    // starts it again); a record synth whose take just completed
    // (stopRecording). /error -1 turns off the server's error reports, so a
    // message to such a node fails silently, where it would post "FAILURE IN
    // SERVER ... Node not found" (which test/run_engine_check.sh fails on)
    // and send a /fail reply; /error -2 turns them on again. The server
    // counts the two until the end of the bundle, so the reports are off for
    // these messages only, also when makeBundle flattens this bundle into a
    // larger one (voiceOn's): a voice or grain synth's /s_new after it is
    // still reported when it fails (#498).
    sendToSynth { arg ... msgs;
        context.server.sendBundle(nil, *([['/error', -1]] ++ msgs ++ [['/error', -2]]));
    }

    // End a voice or grain synth within switchCutTime through its kill
    // fade, whatever release it is already in. Not a second forced release:
    // EnvGen starts a forced release only when its gate crosses -1 from
    // above, so one already in a release(grainRelease) ignores a shorter one.
    cutSynth { arg synth;
        if (synth.isPlaying) { this.sendToSynth(synth.setMsg(\kill, 1)) };
    }

    // The gate of a synth's ASR envelope: 1 in its first control block
    // (Impulse.kr(0) is a single impulse at the start), the gate control
    // from then on. EnvGen starts only when its gate rises above 0, so a
    // synth gated off in the block it was created in (voiceOn and voiceOff
    // in one bundle) would never start its envelope and never free; this
    // way it starts in that first block and releases from the next. Later
    // blocks see the gate unchanged, negative values included (a max with
    // 0 would turn a forced release into the full natural one), so
    // releases, forced releases and re-gates are unchanged.
    openedGate { arg gate;
        ^Select.kr(Impulse.kr(0) > 0, [gate, 1])
    }

    // Kill fade multiplied into every voice and grain synth's output: level 1
    // until the kill control rises above 0 (an EnvGen that has not been
    // triggered holds its first level), then a linear switchCutTime fade to
    // 0 that frees the synth, independent of its ASR. Kill is the fade's
    // trigger, not a gate, so it also works when it arrives in the synth's
    // first control block (a gate that starts at 0 never starts).
    killFade { arg kill;
        ^EnvGen.kr(Env([1, 0], [switchCutTime]), kill, doneAction: 2)
    }

    // The voice's pan on a buffer or input grain synth's stereo output, as a
    // balance: the far channel is turned down (pan -1 leaves the left only,
    // 1 the right only) and a centered voice is unchanged. Not a Balance2,
    // which takes 3 dB off both channels at the center.
    panBalance { arg sig, pan;
        ^sig * [1 - pan.clip(0, 1), 1 + pan.clip(-1, 0)]
    }

    // One channel (audio or control rate) with every NaN, inf or denormal
    // sample replaced by 0 (CheckBadValues); every other sample passes
    // unchanged, bit for bit (Select)
    zeroBadValues { arg sig;
        ^if (sig.rate == \audio) {
            Select.ar(CheckBadValues.ar(sig, 0, 0) > 0, [sig, DC.ar(0)])
        } {
            Select.kr(CheckBadValues.kr(sig, 0, 0) > 0, [sig, DC.kr(0)])
        }
    }

    // A voice's signal without what lies under the audible range: a 12 dB
    // per octave highpass at subsonicCutoff. For the voice types whose
    // synthesis makes a component at or near 0 Hz (FM and Ring, #309; since
    // 3.8 Noise, whose pink noise has energy there, and Formant, whose
    // bursts carry DC; since 4.0 Karplus, whose plucks carry DC, #1345),
    // before their voice bus, so it reaches neither the
    // grains (which would turn it into a tone at the grain rate), the
    // crossmod follower, the sends nor the master's limiter and saturation.
    subsonicBlock { arg sig;
        ^HPF.ar(sig, this.subsonicCutoff)
    }
    subsonicCutoff { ^15 }

    // Set controls on a synth only if it is running. A voice's synth (voice,
    // grain or mod key) may have freed a moment ago (see watchVoiceSynth), so
    // it goes through sendToSynth; the effects chain's (effectKeys) never
    // ends on its own, so a plain set, whose failure the server reports
    setSynth { arg key ... controls;
        var synth = synths[key];
        if (synth.notNil) {
            if (effectKeys.includes(key)) { synth.set(*controls) } { this.sendToSynth(synth.setMsg(*controls)) };
        };
    }

    // The engine's areas: every method named strataArea<Name>, this class's
    // own and its extensions' (this.class.methods holds both), returns an
    // Event with the area's order and phases (see alloc). Each Event gets
    // its name: <Name> with its first letter lowercased (\rings for
    // strataAreaRings). Two areas with one order are an error. Returned in
    // ascending order. An allocState hook that allocated buffers is
    // followed by a drain (drainReplies, #1387), so alloc reads one area's
    // /done replies before the next area allocates its own.
    strataAreas {
        var found = List.new, orders = IdentityDictionary.new;
        this.class.methods.do({ arg method;
            var selector = method.name.asString, area, name;
            if ((selector.size > 10) and: { selector.beginsWith("strataArea") } and: { selector[10].isUpper }) {
                area = this.areaCall(method.name);
                name = (selector[10].toLower.asString ++ selector.copyToEnd(11)).asSymbol;
                area[\allocState] !? { arg hook;
                    area[\allocState] = this.areaCall(\drainingHook, hook, "the engine's start", name);
                };
                if (orders[area[\order]].notNil) {
                    Error("Strata: the % and % areas share order %".format(orders[area[\order]], name, area[\order])).throw;
                };
                orders[area[\order]] = name;
                area[\name] = name;
                found.add(area);
            };
        });
        ^found.sort({ arg a, b; a[\order] < b[\order] }).asArray
    }

    // Call a method from a method frame (#211). sclang 3.13 and 3.14.1 free
    // a function's frame as it returns, while a method frame that a kept
    // closure holds (a SynthDef function, a command, an onFree, a fork)
    // keeps its caller slot: called straight from a function, it would
    // point at freed memory, which the collector's scan, once its colors
    // come round, takes for a live object, corrupting a free list. A method
    // frame is never freed that way, and this one clears its own caller as
    // it returns. Never a tail call: ^this.performList(...) would give the
    // method this one's caller instead. Every area hook, strataAreas and a
    // method that keeps a closure, called from a function, go through it
    // (a structure test checks; docs/notes/engine/structure.md).
    areaCall { arg selector ... args; var result; result = this.performList(selector, args); ^result }

    // CroneEngine's addPoll, for a name no poll holds yet. A name another
    // engine on the same server already holds (CronePollRegistry keeps the
    // first poll of a name) gives that poll back without counting it among
    // this engine's pollNames, so neither norns' deinit nor a rolled-back
    // alloc (releaseCroneRegistrations) removes another engine's poll (#499)
    addPoll { arg name, func, periodic = true;
        var held = CronePollRegistry.getPollFromName(name.asSymbol);
        if (held.notNil) { ^held };
        ^super.addPoll(name, func, periodic)
    }

    // What norns' deinit undoes before free, for an alloc that raised:
    // Crone calls deinit only on an engine whose alloc returned, so the
    // commands' OSC defs would stay and this engine's polls would stay in
    // CronePollRegistry, where the next engine would get them (its
    // bufferState reporting this one's slots) (#499)
    releaseCroneRegistrations {
        commands.do({ arg command; command.oscdef.free });
        pollNames.do({ arg name; CronePollRegistry.remove(name) });
        pollNames.clear;
    }

    // One phase (\stop or \free) of every area in the list, in descending
    // order, each under its own try (#499): an area that raises is named in
    // one invariant line (warnInvariant) and the others still run, so every
    // node is still freed before any bus or buffer and nothing an area made
    // is left behind by another's error. free runs it over every area;
    // alloc's rollback over the areas whose start or allocState began.
    // The stop phase first marks the engine past stop (pastStop), before
    // any area's stop runs. The replies the phases make are read as they
    // go (#1387): once after every area's stop (drainReplies: an /n_end per
    // node freed), after an area's free once drainBatch buffers were freed
    // since the last drain (drainAfter: a /done per buffer), and once at
    // the free pass's end if any is left, so free returns with none left
    // for sclang to read, and norns' deinit's own sync, whose wait has no
    // bound, meets an empty socket.
    // Free's own passes (list is areas; alloc's rollback passes its own
    // lists) run once: free waits for the server between areas (#1387), so
    // a second free can come while the first waits (a second /engine/load
    // during norns' deinit), and it found areas still set and freed the
    // half-freed engine again. The first free's thread owns both passes
    // (areaState[\freeing]); any other call, or a later one from the same
    // thread, waits in the stop pass for the first to finish
    // (awaitFirstFree) and returns, and its free pass returns too. The
    // first is marked done at the end of its free pass, or as soon as
    // either pass raises (an error outside every area's try: protect), and
    // the record then drops its thread: on norns that is Crone's setEngine
    // fork, whose function keeps its home frames (#211)
    runAreaPhases { arg list, phase;
        var freeing = areaState !? { areaState[\freeing] }, owns = false;
        if ((list === areas) and: { areaState.notNil }) {
            if (freeing.notNil and: { freeing[\thread] !== thisThread }) {
                if (phase == \stop) { this.awaitFirstFree(freeing) };
                ^this
            };
            if (phase == \stop) { areaState[\freeing] = freeing = (thread: thisThread, done: false) };
            owns = freeing.notNil;
        };
        protect { this.runEachArea(list, phase) } { arg error;  // (each area's raise caught there)
            if (owns and: { (phase == \free) or: { error.notNil } }) {
                freeing[\done] = true;
                freeing[\thread] = nil;
            };
        };
    }

    // A second free's wait for the first (runAreaPhases): until the first
    // is done, at most freeWaitSeconds (wall time), and not at all outside
    // a routine (the main thread cannot wait) or once it is done. The first
    // can die without finishing (its routine stopped while it waits for the
    // server): norns' deinit waits on free with no bound, so an unbounded
    // wait here would hang every later engine load until norns restarts.
    // At the bound: one console line (count and line in
    // areaState[\freeGivenUp]), and the second returns without freeing
    // anything: freeing again from here could free what the first already
    // had (a node twice, a buffer's number handed back to sclang's
    // allocator twice, so two later buffers would share it). A first free
    // that is only slow goes on and frees everything when it finishes. One
    // that died leaves what it had not reached: the old engine's nodes may
    // go on sounding (its master writes to the output if the stop pass
    // never reached the effects area) and hold real-time memory, so the
    // next engine's starts can fail; the line says to restart norns then.
    awaitFirstFree { arg freeing;
        var start = Main.elapsedTime, bound, line;
        if (freeing[\done] or: { thisThread === thisProcess.mainThread }) { ^this };
        bound = this.freeWaitSeconds;
        while { freeing[\done].not and: { (Main.elapsedTime - start) < bound } } { this.freeWaitStep.wait };
        if (freeing[\done].not) {
            line = "strata: the engine's free: the free begun before it has not finished within % s; going on without freeing (that free may still finish; if the sound is wrong, restart norns: SYSTEM > RESTART)".format(bound.round(0.01));
            if (areaState[\freeGivenUp].isNil) { areaState[\freeGivenUp] = (count: 0, line: "") };
            areaState[\freeGivenUp][\count] = areaState[\freeGivenUp][\count] + 1;
            areaState[\freeGivenUp][\line] = line;
            line.postln;
        };
    }

    // The bound of awaitFirstFree: a free's worst case is its passes' work
    // (under a second) and one drain given up in each pass (a give-up
    // stops the pass's later drains), so three give-ups leave a give-up's
    // room
    freeWaitSeconds { ^3 * this.syncGiveUpSeconds }

    // How often awaitFirstFree looks
    freeWaitStep { ^0.05 }

    // One phase of runAreaPhases: every area's, in descending order
    runEachArea { arg list, phase;
        if (areaState.notNil) { areaState[\drainLost] = nil };
        if ((phase == \stop) and: { areaState.notNil }) { areaState[\pastStop] = true };
        list.reverseDo({ arg area;
            var hook = {
                try { area[phase].value } { arg error;
                    this.warnInvariant("the % area's % raised: %".format(area[\name], phase, error.errorString));
                };
            };
            if (phase == \free) { this.areaCall(\drainAfter, hook, "the engine's free") } { hook.value };
        });
        // (the stop pass's /n_end, one a node; the free pass's /done left
        // under a batch, so free returns with none unread)
        if ((phase == \stop) or: { this.undrainedBuffers != 0 }) { this.areaCall(\drainReplies, "the engine's " ++ phase) };
    }

    // Wait until the server has answered everything sent before (one
    // strataSync), so the replies it made (a /done per buffer, an /n_end
    // per node) are read before the engine asks for more (#1387). sclang
    // reads its socket only between language calls, and alloc and free
    // each ran as one long stretch: the replies of an alloc (about 285
    // behind one stretch) or a free (about 285) overflow a Pi 4's socket
    // (about 190), and a reply the kernel drops is lost for good. Paced in
    // batches of drainBatch buffers (drainAfter: alloc's allocState through
    // strataAreas, free's free here; free's stop once at its end), no
    // stretch passes a batch less one and one area's replies (the window
    // bank's 120 going in chunks of 40, allocWindowBank; free's stop
    // pass, an /n_end per node the engine holds, 117 in the structure
    // check's session at a played session's most and about 154 at worst:
    // lifecycle.md, What the start and the free send sclang). Each drain
    // also marks the buffer count it read
    // (areaState[\drainedBuffers], which drainAfter's batches count from). Only in a routine
    // (nothing can wait outside one; alloc and norns' deinit run in one),
    // and not once a drain of the same phase was given up (the server not
    // answering: each would wait its bound), which posts its line and goes
    // on.
    drainReplies { arg what;
        if (areaState.notNil) { areaState[\drainedBuffers] = this.cachedBufferCount };
        if (areaState.isNil or: { areaState[\drainLost] == true } or: { thisThread.isKindOf(Routine).not }) { ^this };
        if (this.areaCall(\strataSync, what, "going on").not) { areaState[\drainLost] = true };
    }

    // hook wrapped in drainAfter, as a function the engine keeps (an
    // area's allocState, strataAreas). Made here, in a method called
    // through areaCall, never in strataAreas itself: a kept function keeps
    // the frame it was made in and that frame's callers, and alloc calls
    // strataAreas straight from norns' fork function, whose frame sclang
    // frees as it returns (#211; the structure check walks every hook's
    // frames up to areaCall)
    drainingHook { arg hook, what, name;
        ^{ this.areaCall(\drainAfter, hook, what, name) }
    }

    // Run hook (an area's allocState or free), then drain once drainBatch
    // buffers or more were allocated or freed since the last drain (each
    // one /done), or, after the last area's allocState (name), if any
    // were: the defs' 74 replies come next. A drain is a round trip and a
    // block or two of the server's, so an area with few or no buffers
    // waits for none of its own; no stretch passes drainBatch less one and
    // one area's buffers (the window bank drains within itself)
    drainAfter { arg hook, what, name;
        var last;
        if (areaState[\drainedBuffers].isNil) { areaState[\drainedBuffers] = this.cachedBufferCount };
        hook.value;
        last = name.notNil and: { areas.reverse.detect({ arg area; area[\allocState].notNil }) !? { arg area; area[\name] == name } ? false };
        if ((this.undrainedBuffers.abs >= this.drainBatch) or: { last and: { this.undrainedBuffers != 0 } }) {
            this.areaCall(\drainReplies, what)
        };
    }

    // The buffers allocated (above 0) or freed (below) since the last
    // drain, from sclang's cache (0 before the first)
    undrainedBuffers {
        ^areaState[\drainedBuffers] !? { arg count; this.cachedBufferCount - count } ? 0
    }

    // How many buffers' /done replies a drain may leave for the next
    drainBatch { ^40 }

    // The buffers sclang holds on this server (Buffer's cache: every
    // allocation adds one, every free takes one away)
    cachedBufferCount {
        var count = 0;
        Buffer.cachedBuffersDo(context.server, { count = count + 1 });
        ^count
    }

    // Whether the engine is past stop (#942): true once runAreaPhases has
    // begun a stop phase (free's, or a rolled-back alloc's), so from before
    // the first area's stop runs; false from alloc (which makes areaState
    // anew) until then. The one record of it, areaState[\pastStop]: an area
    // whose own flag meant the same reads this instead (freeze, onsets;
    // modulation and envelopes keep theirs only for "not started yet"), and
    // the voices read it where a synth's end would start it again. No
    // closure: hits read it hundreds of times a second
    pastStop { ^areaState.notNil and: { areaState[\pastStop] == true } }

    // ---- Bounded waits for a server reply (#1352) ----
    // Server.sync (NetAddr.sync, the same code in SuperCollider 3.13.0 and
    // 3.14.1), Buffer.getn and Bus.get send their request and wait for its
    // reply with no bound. sclang reads its socket only between language
    // calls, so a burst of replies can fill its receive buffer, and one
    // reply the kernel drops would stop that routine or callback for good
    // (#1348). The engine waits only through serverReply: the request sent
    // once, sent again every syncRetrySeconds while no reply came (a
    // /sync, a /b_getn or a /c_get, each answered again; a resent /sync is
    // still a barrier, since the server runs its commands in order), and
    // given up at its bound with one console line. With no reply lost it
    // sends the one message and runs its action from the reply's responder,
    // as the class library does, so no timing moves.

    // Seconds between a request's sends while no reply came
    syncRetrySeconds { ^1 }

    // Seconds a request waits for its reply before it gives up: 5; the
    // engine check sets a shorter one (areaState[\syncGiveUpSeconds]; nil: 5)
    syncGiveUpSeconds { ^(areaState !? { areaState[\syncGiveUpSeconds] }) ? 5 }
    syncGiveUpSeconds_ { arg seconds; areaState[\syncGiveUpSeconds] = seconds }

    // The bound of a sync whose answer waits for the server's file work on
    // frames of audio at rate (a load's reads, a save's or an analysis's
    // writes): syncGiveUpSeconds and a second per second of audio, so a
    // long file on a slow card is never given up while the server works
    fileSyncSeconds { arg frames, rate;
        ^this.syncGiveUpSeconds + (frames / (rate ? context.server.sampleRate).max(1))
    }

    // Send message (an Array) to the server and call action once: with the
    // reply at path whose first arguments are template, or with nil once
    // seconds (syncGiveUpSeconds unless given) passed with none, after the
    // give-up's line (lostReply: what the request was for, then outcome:
    // what the give-up does there). Timed in wall time, so a late
    // routine's logical time never shortens a bound. The responder, the
    // resends and the timer end with the reply or the give-up, whichever
    // comes first, and nothing else: an engine freed meanwhile still waits
    // its bound, as its routines waited for the server's reply after a
    // free before (the files area's routine drains a save's float files
    // and its preparation after the free, files.md)
    serverReply { arg what, outcome, path, template, message, action, seconds;
        var server = context.server, start = Main.elapsedTime, done = false, watcher, resend, timer;
        var finish = { arg reply;
            done = true;
            watcher.free;
            resend.stop;
            timer !? { timer.stop };
            if (reply.isNil) { this.lostReply(what, outcome, path, seconds) };
            action.value(reply);
        };
        seconds = seconds ? this.syncGiveUpSeconds;
        watcher = OSCFunc({ arg msg; if (done.not) { finish.value(msg) } }, path, server.addr, argTemplate: template);
        resend = Routine({ loop { server.sendMsg(*message); this.syncRetrySeconds.wait } });
        timer = Routine({
            // (out of reach of finish first: a Routine never stops itself)
            timer = nil;
            if (done.not) { finish.value(nil) };
        });
        server.sendMsg(*message);
        SystemClock.schedAbs(start + this.syncRetrySeconds, resend);
        SystemClock.schedAbs(start + seconds, timer);
    }

    // A request given up (serverReply): one console line, and the count and
    // the last line in areaState[\lostReplies] (the engine check reads them)
    lostReply { arg what, outcome, path, seconds;
        var line = "strata: %: no % from the server within % s; %".format(what, path, seconds.round(0.01), outcome);
        var lost;
        if (areaState[\lostReplies].isNil) { areaState[\lostReplies] = (count: 0, line: "") };
        lost = areaState[\lostReplies];
        lost[\count] = lost[\count] + 1;
        lost[\line] = line;
        line.postln;
    }

    // Inside a routine, in place of Server.sync: a /sync of its own through
    // serverReply. True once its /synced came, false at the give-up (after
    // its line); the caller decides what a give-up does (outcome says it)
    strataSync { arg what, outcome, seconds;
        var condition = Condition(false), id = UniqueID.next, answered = false;
        this.serverReply(what, outcome, '/synced', [id], ['/sync', id], { arg reply;
            answered = reply.notNil;
            condition.test = true;
            condition.signal;
        }, seconds);
        condition.wait;
        ^answered
    }

    // In place of Buffer.getn: the first count values of buffer through
    // serverReply; action gets them (an Array), or nil at the give-up
    bufferValues { arg what, outcome, buffer, count, action;
        this.serverReply(what, outcome, '/b_setn', [buffer.bufnum, 0], ['/b_getn', buffer.bufnum, 0, count],
            { arg reply; action.value(reply !? { reply.copyToEnd(4) }) });
    }

    // In place of Bus.get: a one-channel control bus's value through
    // serverReply; action gets it, or nil at the give-up
    busValue { arg what, outcome, bus, action;
        this.serverReply(what, outcome, '/c_set', [bus.index], ['/c_get', bus.index],
            { arg reply; action.value(reply !? { reply[2] }) });
    }
}
