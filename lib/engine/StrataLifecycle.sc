// StrataLifecycle.sc
// A voice's synths over their life: starting, placing, re-gating,
// replacing, fading, cutting and releasing them (replace, never stack).
// See docs/notes/engine/lifecycle.md and docs/notes/engine/memory.md.

+ Engine_Strata {
    // The voice's own voice synth, of its type's def (voiceDefFor), from
    // voiceControls, with the own note's park and expression (ownNotePairs,
    // the notes area's), at the head of voiceGroup
    startVoiceSynth { arg voice;
        var defName = this.voiceDefFor(voice);
        ^this.watchVoiceSynth(voice, this.voiceKey(voice),
            Synth(defName, [\out, granBuses[voice]] ++ this.controlPairs(defName, voiceControls[voice])
                ++ this.ownNotePairs(voice, defName), target: voiceGroup))
    }

    // Modulation output synth, at the tail of processGroup at the voice's
    // mod speed, with the voice's mix group moved just before it in the same
    // bundle: the mirror the stage writes reaches strataMod in the same
    // block (a re-gated mod synth is already after its group). A group
    // never ends, so these are plain messages.
    startModSynth { arg voice;
        var mod = Synth.basicNew(\strataMod, context.server);
        context.server.sendBundle(nil,
            mod.newMsg(processGroup, [\in, granBuses[voice], \out, modBuses[voice]] ++ this.modSpeedPairs(voice), \addToTail),
            ['/n_before', this.voiceMixGroup(voice).nodeID, mod.nodeID]);
        ^this.watchVoiceSynth(voice, this.modKey(voice), mod)
    }

    // The voice's mod speed as strataMod controls; empty until Lua has sent one
    modSpeedPairs { arg voice;
        ^if (modSpeeds[voice].notNil) { [\speed, modSpeeds[voice]] } { [] }
    }

    // The voice-level (buffer and input sources) and grain controls a grain
    // synth for the voice's current source takes, then the ring it reads and
    // the history it reads it at (grainReadPairs, the freeze area's answer;
    // empty for a buffer source), last so they win over the kept history:
    // the synth source's ring at history 0, the input ring at the voice's
    // history, or a frozen input voice's copy at history 0.
    grainControlPairs { arg voice;
        var defName = this.grainDefFor(voice);
        var pairs = this.controlPairs(defName, grainControls[voice]);
        if (grainSource[voice] != 0) { pairs = this.controlPairs(defName, voiceControls[voice]) ++ pairs };
        ^pairs ++ this.grainReadPairs(voice)
    }

    // The grain synth for the voice's current source, with its current
    // grain controls and its source kind's path (out: voicePathBus). Buffer
    // and input sources also take the voice-level controls the grain SynthDef
    // has (pan, bend, the frequency crossmod). The rate switch is always set
    // explicitly: the synth source's strataGrainRing reads the voice's ring
    // with pan and rateLevel 0 (its voice synth already applies them;
    // rateLevel 0 makes the bend and frequency crossmod term 1) and its mod
    // buses on the silent bus, never control bus 0 (the input amplitude
    // follower on norns); the input source's reads the input ring with
    // them on, as a buffer source's strataGrainBuf does. The ring a
    // strataGrainRing reads comes with its grain controls (grainControlPairs).
    // A strataGrainRing is kept in ringReaders (and, reading a frozen input
    // voice's copy, in the freeze area's inputReaders) and a strataGrainBuf
    // in grainSlots (with its slot, so a slot change reaches it in its
    // release too: bufferChanged) until it frees. An extra note's grain
    // synth (3.5, the notes area's startNoteSynth) is this with the note's
    // controls (notePairs, last so they win) and its own watcher (watch, a
    // function of the new synth returning it): nil for the voice's own grain
    // synth, watched by watchVoiceSynth, which takes the own note's park and
    // expression when it sounds the own note (ownNotePairs).
    startGrainSynth { arg voice, target, addAction, notePairs, watch;
        var source = grainSource[voice];
        var defName = this.grainDefFor(voice);
        var args = [\out, this.voicePathBus(voice, source)], synth, note, stretch;

        case
        { source == 0 } {
            args = args ++ [\rateLevel, 0, \pan, 0,
                \modBus1, silentBus.index, \modBus2, silentBus.index, \modBus3, silentBus.index];
        }
        { source == this.inputSource } { args = args ++ [\rateLevel, 1] }
        { args = args ++ [\rateLevel, 1] ++ this.bufferSlotPairs(voice) };
        note = notePairs ?? { this.ownNotePairs(voice, defName) };
        if (defName == \strataGrainBuf) {
            stretch = this.readyStretchInfo(voice, note);
            args = args ++ if (stretch.notNil) { this.stretchBindingPairs(stretch, voice) }
                { [\stretchPhaseMap, this.neutralStretchMap.bufnum] };
        };
        synth = Synth(defName, args ++ this.grainControlPairs(voice) ++ note, target, addAction);
        if (stretch.notNil) { this.areaCall(\retainStretchMap, synth, stretch[\buffer]) };
        synth = if (watch.notNil) { watch.value(synth) } { this.watchVoiceSynth(voice, this.grainKey(voice), synth) };
        case
        { defName == \strataGrainBuf } { grainSlots[synth] = source - 1 }
        { defName == \strataGrainRing } {
            this.ringReaders[synth] = voice;
            this.noteInputReader(voice, synth);
        };
        ^synth
    }

    // A buffer-sourced voice's slot as strataGrainBuf controls (bufnums,
    // valid length, record head bus and, for a slot holding audio, rate
    // scale: see bufferChanged); empty for the synth and input sources
    bufferSlotPairs { arg voice;
        var slot = grainSource[voice] - 1;
        if (grainSource[voice].inclusivelyBetween(1, numBuffers).not) { ^[] };
        ^[\bufnumL, buffersL[slot].bufnum, \bufnumR, buffersR[slot].bufnum] ++ this.slotLengthPairs(slot)
    }

    // Whether the voice's source is a buffer slot that reads 0 s (a load's
    // gap, a clear, a replace take: bufferFrames 0, #1379)
    voiceSlotReadsEmpty { arg voice;
        ^grainSource[voice].inclusivelyBetween(1, numBuffers) and: { bufferFrames[grainSource[voice] - 1] == 0 }
    }

    // A slot's valid length, record head bus and gain (3.7: the buffers
    // area's slotGain) as strataGrainBuf controls, with its rate scale only
    // when it holds audio: a slot that empties (clear, record) must not
    // retune the grains still fading out (hasAudio's lag)
    slotLengthPairs { arg index;
        var frames = bufferFrames[index];
        var head = [\recHeadBus, this.slotHeadBus(index).index, \slotGain, this.slotGain(index)];
        ^(if (frames > 0) { [\bufFrames, frames, \bufRateScale, this.bufferRateScale(index)] } { [\bufFrames, 0] }) ++ head
    }

    // A new grain synth for the voice's source, placed so the node order
    // holds after any history of switches: the synth source's at the head
    // of processGroup (it writes the voice's synth path; the stage reads it
    // later in processGroup), any other at the head of the voice's mix
    // group, so its stage, at the group's tail, reads it in the same block.
    // Never created next to another synth: that one may already have freed
    // on the server without sclang knowing yet (an /s_new to a missing
    // target creates nothing, leaving a grain synth that never frees); a
    // group never ends.
    startPlacedGrainSynth { arg voice;
        if (grainSource[voice] == 0) { ^this.startGrainSynth(voice, processGroup, \addToHead) };
        ^this.startGrainSynth(voice, this.voiceMixGroup(voice), \addToHead)
    }

    // Start a voice: every synth it still has is re-gated instead of
    // stacking a new one. A running voice's synths only take the voiceOn
    // values (with the own note's park and expression, which voiceOn has
    // reset: ownNotePairs). A released voice's synths that are still in their release
    // get gate 1 (the ASR restarts its attack from the current level) and
    // the values with set; the ones already freed are started. A releasing
    // synth that no longer fits the source (it changed while the voice was
    // stopped), or a releasing slot reader whose slot reads 0 s (#1379), is
    // treated as replaceGrainSynth treats the synths it replaces, before
    // anything new starts: a grain synth built for another
    // source finishes its release and a voice synth (the source is no
    // longer the synth) is given a forced release (release(grainRelease)),
    // both as the voice's fadingSynths (fadeSupersededSynths), so the next
    // switch or mismatched start can cut them and the voice holds at most
    // its live synths, one fading and one cutting set (#46). A releasing
    // voice synth of another type (3.8) is cut instead (below). New grain
    // synths are placed by startPlacedGrainSynth; the mix group is already
    // before a re-gated mod synth. A synth whose start the server never
    // ran is forgotten by its start's judgment (startJudged), so a voiceOn
    // after it starts it again, never re-gates it.
    gateVoice { arg voice;
        var releasing = releasingSynths[voice];
        var voiceKey = this.voiceKey(voice), grainKey = this.grainKey(voice), modKey = this.modKey(voice);
        var stillReleasing = { arg key; var synth = releasing[key]; synth.notNil and: { synth.isPlaying } };
        var superseded = List.new, scanRestart = [];

        // a voiceOn starts the count of restarts again (restartAllowed, #940)
        areaState[\voices][\restarts][voice].clear;

        if ((grainSource[voice] != 0) and: { stillReleasing.(voiceKey) }) {
            this.sendToSynth(releasing[voiceKey].releaseMsg(grainRelease));
            superseded.add(releasing.removeAt(voiceKey));
        };
        // (#1379: so is a releasing slot reader while its slot reads 0 s: it
        // holds the slot's last length, and re-gated it would scan on at it,
        // silent; a new reader waits for the length, as Lua counts it)
        if (synths[grainKey].isNil and: { stillReleasing.(grainKey) }
            and: { (releasedGrainSource[voice] != grainSource[voice]) or: { this.voiceSlotReadsEmpty(voice) } }) {
            superseded.add(releasing.removeAt(grainKey));
        };
        this.fadeSupersededSynths(voice, superseded);

        // Voice synth: synth source only. A releasing one of another type
        // (setVoiceType while the voice was stopped) is cut, never taken back
        // (3.8, ruling 15): the old type's tail never comes back, and the
        // voice holds two voice synths at most, the new and the cut
        if (grainSource[voice] == 0) {
            if (stillReleasing.(voiceKey) and: { releasing[voiceKey].defName.asSymbol != this.voiceDefFor(voice) }) {
                this.freeCuttingSynths(voice);
                this.cutVoiceSynth(voice, releasing.removeAt(voiceKey));
            };
            if (synths[voiceKey].isNil and: { stillReleasing.(voiceKey) }) { synths[voiceKey] = releasing.removeAt(voiceKey) };
            if (synths[voiceKey].isNil) {
                synths[voiceKey] = this.startVoiceSynth(voice);
            } {
                this.sendToSynth(synths[voiceKey].setMsg(\gate, 1, *(this.controlPairs(this.voiceDefFor(voice), voiceControls[voice])
                    ++ this.ownNotePairs(voice, this.voiceDefFor(voice)))));
            };
        };

        // Grain synth: re-gated only if it was built for the current source
        // (one built for another source is fading by now). A re-gated
        // releasing slot reader restarts its scan, as a new one starts it
        // at 0 (every grain start restarts the scan).
        if (synths[grainKey].isNil and: { stillReleasing.(grainKey) }) {
            synths[grainKey] = releasing.removeAt(grainKey);
            if (synths[grainKey].defName.asSymbol == \strataGrainBuf) { scanRestart = [\t_scanReset, 1] };
        };
        if (synths[grainKey].isNil) {
            synths[grainKey] = this.startPlacedGrainSynth(voice);
        } {
            // with the slot as it is now: bufferChanged sends a releasing grain
            // synth bufFrames 0 only; with the ring grainControlPairs gives
            {
                var synth = synths[grainKey], note = this.ownNotePairs(voice, synth.defName.asSymbol);
                var maps = if (scanRestart.notEmpty) { this.stretchResetPairs(voice, synth, note) } { [] };
                this.sendToSynth(synth.setMsg(\gate, 1, *(scanRestart ++ this.bufferSlotPairs(voice) ++ this.grainControlPairs(voice)
                    ++ note ++ maps)));
            }.value;
            this.noteInputReader(voice, synths[grainKey]);
        };

        if (synths[modKey].isNil and: { stillReleasing.(modKey) }) {
            synths[modKey] = releasing.removeAt(modKey);
        };
        if (synths[modKey].isNil) { synths[modKey] = this.startModSynth(voice) } {
            this.sendToSynth(synths[modKey].setMsg(\gate, 1, *this.modSpeedPairs(voice)));
        };
    }

    // Watch one of a voice's synths (key: its voiceKey, grainKey or modKey)
    // until it frees. A released synth is then forgotten. A synth the voice
    // is using frees only if its release ended just as voiceOn re-gated it
    // (the gate arrived too late); it is started again so the voice is
    // never left without it, at most restartLimit times a second
    // (restartAllowed, #940). Nothing restarts once the engine is past stop
    // (pastStop: free's stop phase has begun, #942). Until the server's
    // /n_go confirms that it runs, the synth is kept in unconfirmedStarts with its start time: one
    // whose /s_new failed never sends /n_go or /n_end (startJudged, #497).
    // (the onFree goes through areaCall: a synth it starts again is watched
    // by a frame its own onFree keeps, whose caller must not be this
    // function's frame, freed as it returns, #211)
    watchVoiceSynth { arg voice, key, synth;
        this.watchStart(synth);
        this.watchSynthEnd(synth, { this.areaCall(\voiceSynthFreed, voice, key, synth) });
        ^synth
    }

    // A voice's synth has freed (watchVoiceSynth): forgotten, and started
    // again if the voice still uses it, the engine is not past stop
    // (pastStop) and the voice's restarts allow it (restartAllowed)
    voiceSynthFreed { arg voice, key, synth;
        if (releasingSynths[voice][key] === synth) { releasingSynths[voice].removeAt(key) };
        fadingSynths[voice].remove(synth);
        cuttingSynths[voice].remove(synth);
        this.forgetGrainReader(synth);
        if (synths[key] === synth) {
            synths.removeAt(key);
            if (this.pastStop or: { this.restartAllowed(voice, key).not }) { ^this };
            case
            { key == this.voiceKey(voice) } {
                if (grainSource[voice] == 0) { synths[key] = this.startVoiceSynth(voice) };
            }
            { key == this.grainKey(voice) } { synths[key] = this.startPlacedGrainSynth(voice) }
            { synths[key] = this.startModSynth(voice) };
        };
    }

    // The most times one voice's synths are started again after freeing
    // themselves within restartWindow seconds, between two voiceOns (#940).
    // A real restart loop (a synth that frees itself as it starts, #458's
    // ran at 20 Hz) turns over at the server's round trip, a hundred times
    // a second or more, so 32 stops it within a fraction of a second; a
    // player trilling a key in release mode meets a late gate a few times
    // a second, which a lower limit would silence. Every voiceOn starts
    // the count again
    restartLimit { ^32 }
    restartWindow { ^1 }

    // Whether the voice's synth under key, which freed itself while the
    // voice used it, may be started again: yes while the voice's restarts
    // within restartWindow number under restartLimit, the time noted. Past
    // it the restart is refused and the voice left without that synth until
    // its next voiceOn (gateVoice starts what a voice is missing), with one
    // invariant line for the run of restarts: the refusal's time is noted
    // too, so the times number restartLimit + 1 and a later refusal in the
    // run posts nothing. An inlined while, no closure
    restartAllowed { arg voice, key;
        var times = areaState[\voices][\restarts][voice], now = Main.elapsedTime;
        while { times.notEmpty and: { (now - times[0]) > this.restartWindow } } { times.removeAt(0) };
        if (times.size < this.restartLimit) { times.add(now); ^true };
        if (times.size == this.restartLimit) {
            times.add(now);
            this.warnInvariant("voice %'s synths freed themselves % times within % s: % is not restarted again until the voice's next start (#940)".format(
                voice + 1, this.restartLimit + 1, this.restartWindow, key));
        };
        ^false
    }

    // A new synth playing from now on (register(true), so gateVoice can
    // re-gate it at once; isPlaying only once NodeWatcher watches it: only
    // then can a /n_go come), and kept in unconfirmedStarts with its start
    // time until its /n_go (or /n_end): every voice, grain and mod synth's
    // and every note synth's (#497). A start still unconfirmed
    // startConfirmWait after it is judged then, by a timer of its own
    // (judge, a Routine), with no command needed (#1019: until then only
    // the voice's next voiceOn or cut judged it, and every record kept the
    // dead node meanwhile): the timer is stopped at the synth's /n_go or
    // /n_end, whichever path brings it (endFailedStart's and
    // startConfirmed's included), so a confirmed start leaves none waiting
    // (startJudged)
    watchStart { arg synth;
        var unconfirmed = this.unconfirmedStarts, confirm, judge;
        synth.register(true);
        if (synth.isPlaying) {
            unconfirmed[synth] = Main.elapsedTime;
            judge = Routine({
                this.startConfirmWait.wait;
                // (out of reach of confirm before the judging: a Routine never stops itself)
                judge = nil;
                this.areaCall(\startJudged, synth);
            });
            confirm = { arg node, what;
                if ((what == \n_go) or: { what == \n_end }) {
                    unconfirmed.removeAt(node);
                    this.unjudgedStarts.removeAt(node);
                    node.removeDependant(confirm);
                    judge !? { judge.stop; judge = nil };
                };
            };
            synth.addDependant(confirm);
            judge.play(SystemClock);
        };
    }

    // A start still unconfirmed at its timer (watchStart) is judged on the
    // server's word alone (#1420): a tree of the engine's nodes taken after
    // the judgment asked (engineTree). A start the tree holds ran, and only
    // its /n_go was lost (sclang's full socket drops replies too, #1391): it
    // is confirmed as its /n_go would have it (startConfirmed). A start the
    // tree lacks never ran (its /s_new failed: no room in the real-time
    // pool, a missing def) or has ended: judgeStart forgets it. No answer at
    // all (the query given up, with serverReply's one line, or the waiting
    // room full) judges nothing: the start is kept unjudged (keepUnjudged)
    // and judged by the next query that answers (#1420's review: a give-up
    // that confirmed it kept a start that really failed for good)
    startJudged { arg synth;
        var tree;
        if (this.pastStop or: { this.unconfirmedStarts[synth].isNil }) { ^this };
        tree = this.engineTree;
        if (this.pastStop or: { this.unconfirmedStarts[synth].isNil }) { ^this };
        if (tree[\ids].isNil) { ^this.keepUnjudged(synth, tree[\query]) };
        this.judgeStart(synth, tree[\ids]);
    }

    // A start judged on a tree (ids) taken after it: confirmed if the tree
    // holds it; else every record forgets it now, out of synths under any
    // key first, so its onFree starts nothing again, then endFailedStart
    // (freed quietly, out of the NodeWatcher, its onFree run: the voice's
    // releasing, fading and cutting sets, ringReaders, grainSlots and
    // inputReaders, or its note slot). The voice is then without that synth
    // until its next voiceOn, which starts what it is missing (gateVoice)
    judgeStart { arg synth, ids;
        if (ids.includes(synth.nodeID)) { ^this.startConfirmed(synth) };
        synths.keys.asArray.do({ arg key; if (synths[key] === synth) { synths.removeAt(key) } });
        this.endFailedStart(synth);
    }

    // The starts no tree answered for (#1420's review): synth -> the number
    // of the query that gave up (or was under way when the waiting room was
    // full). Out of unconfirmedStarts, kept in every record, judged by the
    // first answered query that began after that one (rejudgeStarts): the
    // next start's judgment, or a check from Lua (checkCommands:
    // rejudgeOnCheck); an /n_go or /n_end that comes meanwhile confirms it
    // as ever (watchStart). No timer: a server that never answers again
    // keeps them until the engine's free
    unjudgedStarts {
        var voices = areaState[\voices];
        if (voices[\unjudged].isNil) { voices[\unjudged] = IdentityDictionary.new };
        ^voices[\unjudged]
    }

    keepUnjudged { arg synth, query;
        this.unconfirmedStarts.removeAt(synth);
        this.unjudgedStarts[synth] = query;
    }

    // The unjudged starts a query's tree (ids) may judge: those kept before
    // query began (their number below its)
    rejudgeStarts { arg ids, query;
        var unjudged = this.unjudgedStarts;
        unjudged.keys.asArray.do({ arg synth;
            if (this.pastStop.not and: { unjudged[synth].notNil } and: { unjudged[synth] < query }) {
                unjudged.removeAt(synth);
                this.judgeStart(synth, ids);
            };
        });
    }

    // A check from Lua (checkCommands) judges the unjudged starts again: a
    // query of its own when none is under way or gathering (one under way
    // judges those kept before it began, and a query that answers is
    // followed by one for those kept while it ran: treeAnswered)
    rejudgeOnCheck {
        var tree;
        if (this.pastStop) { ^this };
        tree = this.treeState;
        if (tree[\watched].isEmpty and: { this.unjudgedStarts.isEmpty } and: { tree[\roles].isEmpty }) { ^this };
        if (tree[\running]) {
            tree[\checkDue] = true;
        } {
            if (tree[\gathering].isNil) { this.runTreeQuery([]) };
        };
    }

    // What NodeWatcher does at a synth's /n_go, for one whose /n_go was
    // lost: running, and its watchers told (watchStart's confirm takes it
    // out of unconfirmedStarts)
    startConfirmed { arg synth;
        synth.isRunning = true;
        synth.changed(\n_go);
    }

    // A grain synth that frees reads nothing: it leaves grainSlots,
    // ringReaders and the freeze area's inputReaders
    forgetGrainReader { arg synth;
        this.forgetStretchMap(synth);
        grainSlots.removeAt(synth);
        this.ringReaders.removeAt(synth);
        this.forgetInputReader(synth);
    }

    // Seconds a new synth has for the server's /n_go (a reply within a
    // control block or two) before it counts as never started
    startConfirmWait { ^0.5 }

    // Keep the same end action for the notification and for a later tree
    // that proves the node ended. Removing the object first makes a late
    // notification harmless even if the role has already restarted.
    watchSynthEnd { arg synth, action;
        var watched = this.treeState[\watched];
        watched.add(synth);
        synth.onFree({ watched.remove(synth); action.value });
    }

    // Only nodes we already watched before this query may be missing from
    // its snapshot. A start still waiting for confirmation has its own
    // judgment: a failed start must not run the live role's restart.
    reconcileEnds { arg watched, ids;
        var current = this.treeState[\watched];
        watched.do({ arg synth;
            if (current.includes(synth) and: { ids.includes(synth.nodeID).not }) { this.synthEnded(synth) };
        });
    }

    // One outstanding judgment per persistent role. A newer replacement
    // supersedes its predecessor. Keep the entry on a give-up, until a tree
    // whose query began after the entry was made can judge it.
    judgeRoleStart { arg key, action, onCheck = false;
        var tree = this.treeState;
        tree[\roles][key] = (query: tree[\queries], action: action, onCheck: onCheck);
        if (onCheck.not and: { tree[\running].not } and: { tree[\gathering].isNil }) { this.askTree({}) };
    }

    // A judgment's tree (#1420; its review's race): (ids: the node ids, or
    // nil with no answer; query: the number of the query that answered,
    // or would have). Inside a routine. Only a tree taken after this call
    // answers it (askTree)
    engineTree {
        var condition = Condition(false), found;
        this.askTree({ arg ids, query; found = (ids: ids, query: query); condition.test = true; condition.signal });
        condition.wait;
        ^found
    }

    // The starts' tree queries (areaState[\voices][\tree]): gathering, the
    // judgments asking within treeGatherSeconds of the first (nil when no
    // query is about to begin); running, while one is under way; next, the
    // judgments that asked meanwhile, which the next query answers (each a
    // List of treeWaiterRoom); queries, how many began
    treeState {
        var voices = areaState[\voices];
        if (voices[\tree].isNil) {
            voices[\tree] = (gathering: nil, running: false, next: List.new(this.treeWaiterRoom), queries: 0,
                roles: IdentityDictionary.new, watched: IdentitySet.new);
        };
        ^voices[\tree]
    }

    // Seconds a query waits after its first judgment asked, so the starts of
    // one bundle (their timers due together) share it: a seven-voice
    // switch's starts ask once
    treeGatherSeconds { ^0.01 }

    // Ask for a tree taken after now: waiter (a function of the ids, nil
    // with no answer, and the query's number) is answered by the next query
    // to begin, never by one already under way. scsynth takes a tree's
    // snapshot when the query arrives but sends the reply as a sequenced
    // command (SendReplyCmd), which waits behind a queued /b_read or
    // /b_write, so the reply of a query sent before a start can come after
    // the start's judgment has begun: joined, it would free a start its
    // snapshot predates (#1420's review). One query at a time. A waiter
    // past the waiting room is answered at once with nil and a third
    // argument, true: nothing was asked, so the nil says nothing about any
    // node (#1810: the record area asks again; a waiter of two arguments
    // reads it as any nil)
    askTree { arg waiter;
        var tree = this.treeState;
        case
        { tree[\gathering].notNil } {
            if (tree[\gathering].size < this.treeWaiterRoom) { tree[\gathering].add(waiter) } {
                waiter.value(nil, tree[\queries], true);
            };
        }
        { tree[\running] } {
            if (tree[\next].size < this.treeWaiterRoom) { tree[\next].add(waiter) } {
                waiter.value(nil, tree[\queries], true);
            };
        }
        {
            tree[\gathering] = List.new(this.treeWaiterRoom).add(waiter);
            SystemClock.sched(this.treeGatherSeconds, { this.areaCall(\beginTreeQuery); nil });
        };
    }

    // The gathered judgments' query begins (askTree's sched)
    beginTreeQuery {
        var tree = this.treeState, waiters = tree[\gathering];
        tree[\gathering] = nil;
        if (waiters.notNil) { this.runTreeQuery(waiters) };
    }

    // One query, for waiters (all of whom asked before it began): a /sync
    // of its own first, then, once its /synced has come, the tree, each
    // through serverReply (sent again every syncRetrySeconds, given up at
    // syncGiveUpSeconds with one line). The tree responder exists only from
    // the /synced on, and the server sends a tree it took before the /sync
    // ahead of that /synced (the tree's SendReplyCmd is ahead of the
    // SyncCmd in its queue, and loopback UDP keeps the order), so every tree
    // the responder can take was taken after the /sync ran, which ran
    // after every message sclang sent before it: each waiter's start. A
    // lost /synced or tree reply only waits for its resend; neither can
    // bring an older tree
    runTreeQuery { arg waiters;
        var tree = this.treeState, id = UniqueID.next, query;
        tree[\running] = true;
        tree[\checkDue] = false;
        tree[\queries] = tree[\queries] + 1;
        query = tree[\queries];
        tree[\before] = tree[\watched].reject({ arg synth;
            this.unconfirmedStarts[synth].notNil or: { this.unjudgedStarts[synth].notNil }
        });
        this.serverReply("the engine's node check", "keeping the node records", '/synced', [id], ['/sync', id], { arg synced;
            if (synced.isNil or: { this.pastStop }) { this.areaCall(\treeAnswered, waiters, nil, query) } {
                this.areaCall(\askTreeNodes, waiters, query);
            };
        });
    }

    // runTreeQuery's second step: the tree, once its /synced has come
    askTreeNodes { arg waiters, query;
        var group = context.xg.nodeID;
        this.serverReply("the engine's node check", "keeping the node records", '/g_queryTree.reply', [0, group],
            ['/g_queryTree', group, 0], { arg reply;
                this.areaCall(\treeAnswered, waiters, reply !? { this.treeNodeIDs(reply) }, query);
            });
    }

    // A query's answer (ids, nil without one) to its waiters, and to the
    // unjudged starts kept before it began (rejudgeStarts); then the next
    // query, for the judgments that asked meanwhile, or, after an answer,
    // one for the starts kept unjudged while this one ran (the waiting room
    // full): bounded, since a query that gets no answer is followed by none
    treeAnswered { arg waiters, ids, query;
        var tree = this.treeState, next, error;
        if (ids.notNil and: { this.pastStop.not }) {
            this.reconcileEnds(tree[\before], ids);
            this.rejudgeStarts(ids, query);
            tree[\roles].keys.asArray.do({ arg key;
                var entry = tree[\roles][key];
                if (entry.notNil and: { entry[\query] < query }) {
                    tree[\roles].removeAt(key);
                    entry[\action].value(ids, query);
                };
            });
        };
        tree[\before] = nil;
        // A startup waiter may raise while recreating its nodes. Finish
        // handing off the tree and starting the next query before reporting it.
        waiters.do({ arg each; try { each.value(ids, query) } { arg raised; error = error ? raised } });
        next = tree[\next];
        tree[\next] = List.new(this.treeWaiterRoom);
        tree[\running] = false;
        if (this.pastStop.not) {
            case
            { next.notEmpty or: { tree[\checkDue] } } { this.runTreeQuery(next) }
            { ids.notNil and: { this.unjudgedStarts.values.includes(query) or: { tree[\roles].any({ arg entry; entry[\onCheck].not }) } } } { this.runTreeQuery([]) };
        };
        error !? { error.throw };
    }

    // Room for the judgments gathering for a query or waiting for the next
    // one (each list): the starts that can be unconfirmed at once, a judgment
    // waiting only for a start still unconfirmed. A voice's own synths: its
    // three live (or releasing), one fading and one cutting set (at most
    // three voice and three grain synths in all with the live ones, lifecycle
    // Stopping), so 7; its ring writer, 1; its seven extra note slots, a
    // live and a cutting synth each, 14: 22 a voice, 154 for seven. A switch
    // storm within one query's wait can start more (each switch's starts
    // replace the last's): a judgment past the room is answered at once with
    // no tree (kept unjudged, judged by the next answered query), so the
    // lists never grow past it
    treeWaiterRoom { ^numVoices * (7 + 1 + 14) }

    // The node ids of a /g_queryTree.reply without controls: the root's id
    // and child count precede the depth-first records, each an id and a
    // child count, a synth's (-1) followed by its def
    treeNodeIDs { arg tree;
        var ids = IdentitySet.new, i = 4;
        while { i < tree.size } {
            ids.add(tree[i]);
            i = i + if (tree[i + 1] == -1) { 3 } { 2 };
        };
        ^ids
    }

    // What NodeWatcher does at a synth's /n_end, for one that never started:
    // it is no longer watched and its onFree runs. In case it did start after
    // all (a /n_go held up past startConfirmWait), it is freed, quietly.
    endFailedStart { arg synth;
        this.sendToSynth(synth.freeMsg);
        this.synthEnded(synth);
    }

    synthEnded { arg synth;
        NodeWatcher.unregister(synth);
        synth.isPlaying = false;
        synth.isRunning = false;
        synth.changed(\n_end);
    }

    // Swap a running voice's grain synth for one matching its source: the
    // old one is released (grainRelease) as the new one starts, so one
    // voice never runs two grain paths beyond that release. The new one is
    // placed by startPlacedGrainSynth (the synth source's at the head of
    // processGroup, any other in the voice's mix group).
    // Whatever is fading (what an earlier switch replaced, or what voiceOn
    // handed over when it restarted the voice for another source) is cut
    // first (cutSynth: gone within switchCutTime), so once a switch has been
    // processed the voice has at most one fading grain synth and one fading
    // voice synth. A frozen voice is unfrozen first (the freeze area), and
    // the switch counts as a ring change (ringChanges), so a ring copy still
    // waiting for its fade no longer runs. Every extra note of the voice is
    // cut and each live one restarted on the new source (restartNotes, the
    // notes area's). All of it goes in one bundle, so it lands in one block.
    replaceGrainSynth { arg voice;
        context.server.makeBundle(nil, { this.areaCall(\switchGrainSynth, voice) });
    }

    // replaceGrainSynth's work, inside its bundle
    switchGrainSynth { arg voice;
        var oldGrain, voiceSynth;

        this.unfreezeVoice(voice);
        this.ringChanges[voice] = this.ringChanges[voice] + 1;
        oldGrain = synths.removeAt(this.grainKey(voice));
        this.cutFadingSynths(voice);
        synths[this.grainKey(voice)] = this.startPlacedGrainSynth(voice);
        if (oldGrain.notNil) {
            // A forced release (gate -1 - time), linear over grainRelease;
            // the next switch cuts it with its kill fade
            this.sendToSynth(oldGrain.releaseMsg(grainRelease));
            fadingSynths[voice].add(oldGrain);
        };

        if (grainSource[voice] == 0) {
            if (synths[this.voiceKey(voice)].isNil) {
                synths[this.voiceKey(voice)] = this.startVoiceSynth(voice);
            };
        } {
            // Its sound only reaches the output through the old grain synth,
            // so it releases with it instead of over its own (up to 12 s) release
            voiceSynth = synths.removeAt(this.voiceKey(voice));
            if (voiceSynth.notNil) {
                this.sendToSynth(voiceSynth.releaseMsg(grainRelease));
                fadingSynths[voice].add(voiceSynth);
            };
        };
        this.restartNotes(voice);
    }

    // A running synth voice's new type (3.8, setVoiceType): its voice synth
    // is cut and the type's def started, in one bundle, so it lands in one
    // block. See docs/notes/engine/types.md
    replaceVoiceType { arg voice;
        context.server.makeBundle(nil, { this.areaCall(\switchVoiceType, voice) });
    }

    // Whether the voice's live voice synth is of another def than its type's:
    // a switch made under a spectral freeze, waiting for the unfreeze. No
    // state: one def a type, so the synth's defName is its type
    voiceTypeWaits { arg voice;
        var synth = synths[this.voiceKey(voice)];
        ^synth.notNil and: { synth.defName.asSymbol != this.voiceDefFor(voice) }
    }

    // The one place a waiting switch is applied (the unfreeze of a spectral
    // freeze, unfreezeVoice): on a voice still on its synth source whose
    // voice synth is not of its type, the switch a type change always makes
    // (replaceVoiceType). A voice switched to another source has its voice
    // synth fading; its return to the synth starts the type's def
    applyWaitingVoiceType { arg voice;
        if ((grainSource[voice] == 0) and: { this.voiceTypeWaits(voice) }) { this.areaCall(\replaceVoiceType, voice) };
    }

    // replaceVoiceType's work, inside its bundle: the cutting set freed (a
    // voice then holds the new voice synth and the cut one, never more),
    // the voice synth cut (the kill fade, never a release), the new def at
    // the head of voiceGroup (startVoiceSynth reads voiceDefFor), and the
    // voice's live voice synth notes restarted on it (restartVoiceNotes, the
    // notes area's). The grain synth and the ring writer are untouched, so a
    // frozen voice keeps its ring and its held sound
    switchVoiceType { arg voice;
        var old;
        this.freeCuttingSynths(voice);
        old = synths.removeAt(this.voiceKey(voice));
        if (old.notNil) { this.cutVoiceSynth(voice, old) };
        synths[this.voiceKey(voice)] = this.startVoiceSynth(voice);
        this.restartVoiceNotes(voice);
    }

    // Cut (switchCutTime) the voice's fading synths: those an earlier
    // source switch gated off, and those voiceOn handed over (built for
    // another source while the voice was stopped). The running voice's
    // synths are never among them. Synths an earlier cut left in their kill
    // fade are freed first, so a burst of switches (several inside one
    // switchCutTime: a chord of scene buttons) never piles them up: a voice
    // holds at most one live, one fading and one cutting set of synths (see
    // docs/notes/engine/memory.md). Nothing of a running voice
    // should be left in releasingSynths (voiceOn re-gates a releasing synth
    // or hands it to fadingSynths); one that is is cut too, with a warning.
    cutFadingSynths { arg voice;
        var releasing = releasingSynths[voice];
        [this.voiceKey(voice), this.grainKey(voice)].do({ arg key;
            var synth = releasing.removeAt(key);
            if (synth.notNil) {
                this.warnInvariant("voice % switched with % still releasing".format(voice, key));
                fadingSynths[voice].add(synth);
            };
        });
        this.replaceFadingSynths(voice, []);
    }

    // Synths the voice stopped using while they still release (gateVoice:
    // built for another source; releaseVoice: superseded) become its
    // fadingSynths, as the synths a switch replaces do: the synths an
    // earlier cut left in their kill fade are freed and the fading ones are
    // cut first. Nothing when there are none, so a start that re-gates
    // everything cuts nothing.
    fadeSupersededSynths { arg voice, superseded;
        if (superseded.notEmpty) { this.replaceFadingSynths(voice, superseded) };
    }

    // Free the cutting synths, cut the fading ones, and make newFading the
    // fading set: a voice then holds one cutting and one fading set at most
    replaceFadingSynths { arg voice, newFading;
        this.freeCuttingSynths(voice);
        fadingSynths[voice].do({ arg synth; this.cutVoiceSynth(voice, synth) });
        fadingSynths[voice].clear;
        newFading.do({ arg synth; fadingSynths[voice].add(synth) });
    }

    // cutSynth, remembering the synth until it frees so the next switch can
    // free it at once if its fade has not ended
    cutVoiceSynth { arg voice, synth;
        if (synth.isPlaying) {
            this.cutSynth(synth);
            cuttingSynths[voice].add(synth);
        };
    }

    // Free the voice's synths still in their kill fade, at once. One may
    // have ended its fade on the server already (its /n_end not yet in
    // sclang): sendToSynth keeps that /n_free from being reported. onFree
    // forgets them; they are never in synths or releasingSynths. A synth
    // in the set whose start is unjudged keeps its judgment (startJudged,
    // its timer's own), which frees it if the server never ran it.
    freeCuttingSynths { arg voice;
        cuttingSynths[voice].do({ arg synth;
            if (synth.isPlaying) { this.sendToSynth(synth.freeMsg) };
        });
        cuttingSynths[voice].clear;
    }

    // Gate off a voice's synth trio (each frees itself after its release,
    // even one created in this control block: see openedGate), so later
    // commands to that voice are no-ops. The released synths are kept in
    // releasingSynths until they free, for voiceOn to re-gate. gateVoice
    // leaves nothing releasing beside a voice's running synths (it re-gates
    // a releasing synth or hands it to fadingSynths), so no releasing synth
    // should be under the same key; one that is (with a warning) would
    // otherwise release untracked, out of reach of the next switch's cut, so
    // it joins the fading set the way gateVoice's do (fadeSupersededSynths).
    // Only voice and grain synths have the kill fade; a releasing mod synth
    // is always re-gated by voiceOn, never superseded. Every live extra note
    // of the voice is released with it (releaseNotes, the notes area's).
    releaseVoice { arg voice;
        var superseded = [this.voiceKey(voice), this.grainKey(voice)].select({ arg key;
            var synth = releasingSynths[voice][key];
            synths[key].notNil and: { synth.notNil } and: { synth !== synths[key] }
        }).collect({ arg key; releasingSynths[voice].removeAt(key) });
        if (synths[this.grainKey(voice)].notNil) { releasedGrainSource[voice] = grainSource[voice] };
        if (superseded.notEmpty) { this.warnInvariant("voice % stopped with a superseded synth still releasing".format(voice)) };
        this.fadeSupersededSynths(voice, superseded.select(_.isPlaying));
        [this.voiceKey(voice), this.grainKey(voice), this.modKey(voice)].do({ arg key;
            var synth = synths.removeAt(key);
            if (synth.notNil) {
                this.sendToSynth(synth.setMsg(\gate, 0));
                releasingSynths[voice][key] = synth;
            };
        });
        this.releaseNotes(voice);
    }
}
