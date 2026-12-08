// test/engine_check/notes.scd
// The notes area (lib/engine/StrataNotes.sc, 3.5): its order, its literals
// and state, its four commands' checks (each checks its indices and that
// every continuous argument is finite: a bad one is ignored with one line;
// it clips its continuous arguments and records them), and the note
// lifecycle: extra notes as synths in their slots (a buffer or input voice's
// a grain synth of its own), what reaches them, their release and cut, and
// failed starts. See docs/notes/engine/notes.md.
{ arg h;
var engine = h.engine, server = h.server;
var check = { arg condition, message; h.check(condition, message) };
var command = { arg name ... args; h.command(name, *args) };
var area = engine.strataAreas.detect({ arg each; each[\name] == \notes });
var state = engine.areaState[\notes];
var nan = 0.0 / 0.0;
var nodeCounts, sameReceived, withIgnoredLines, checkState, checkSignatures, checkNoNodes, checkRecorded, checkIgnored;
var checkHookRestored, checkPool;
var slotRecord, slotState, slotSynth, slotCutting, near, controlOf, sentSets, sentValue, startBufferVoice, startInputVoice;
var playNote, neutralExpression, ownGrain, notesOf, neutralSlots;
var checkBufferNotes, checkSlotChurn, checkInputNote, checkGrainFanOut, checkExpression, checkFailedNoteStart;
var startSynthVoice, checkSynthNote, checkSynthChord, checkVoiceFanOut, checkExpressionKinds;
var levelProbe, checkPark, checkVoiceCommands, checkPoolFull, checkPoolRandom, checkPoolShrink, checkCuttingBound;
var heldCount, cuttingCount;
var checkSourceSwitch, checkBufferLoad, checkInputFreeze;
var checkFrozenNotes, checkSpectralNotes;
var wireMessages, sentCount, startValue, checkParkThroughFreeze, checkSilentRestarts, checkOwnNoteOnAccent;
var withheldNote, awaitJudged, checkFailedStartRoom, checkFreedLeaveWatchers, checkRestartPitches, checkExtraNoteGate;
var checkNoteRegion, checkRootNote, checkLiveWithoutSynth, checkHeldNoteRoot, checkStreamNoteRoot;
var checkNoteRange;

// A slot's record (nil while the area keeps none), and its state, its
// synth and its cutting synth
slotRecord = { arg voice, slot; state[\slots] !? { arg slots; slots[voice] !? { arg each; each[slot] } } };
slotState = { arg voice, slot; slotRecord.(voice, slot) !? { arg record; record[\state] } };
slotSynth = { arg voice, slot; slotRecord.(voice, slot) !? { arg record; record[\synth] } };
slotCutting = { arg voice, slot; slotRecord.(voice, slot) !? { arg record; record[\cutting] } };
// Two control values within a float32's reach of each other
near = { arg a, b, tolerance = 0.0001; a.isNumber and: { b.isNumber } and: { (a - b).abs < tolerance } };
// One control of a synth on the server (nil for no synth)
controlOf = { arg synth, name; synth !? { h.getControl(synth, name) } };
// The /n_set messages of a bundle (makeBundle(false)) to a synth, and the
// last value one of them gives a control (nil for none)
sentSets = { arg bundle, synth;
    bundle.select({ arg msg; synth.notNil and: { (msg[0] == 15) or: { msg[0] == '/n_set' } } and: { msg[1] == synth.nodeID } })
};
sentValue = { arg bundle, synth, name;
    var value;
    sentSets.(bundle, synth).do({ arg msg;
        (2, 4 .. (msg.size - 2)).do({ arg index; if (msg[index].asSymbol == name) { value = msg[index + 1] } });
    });
    value
};
// The messages of h.wireUnits' entries, in order (what reached the server)
wireMessages = { arg units; units.collect({ arg unit; unit }).flatten(1) };
// How many of the messages set name to value on synth
sentCount = { arg messages, synth, name, value;
    messages.count({ arg msg;
        synth.notNil and: { (msg[0] == 15) or: { msg[0] == '/n_set' } } and: { msg[1] == synth.nodeID }
            and: { (2, 4 .. (msg.size - 2)).any({ arg index; (msg[index].asSymbol == name) and: { msg[index + 1] == value } }) }
    })
};
// The value a synth's /s_new message gives a control (nil for none): its
// pairs follow the def, node, add action and target
startValue = { arg msg, name;
    var value;
    (5, 7 .. (msg.size - 2)).do({ arg index; if (msg[index].asSymbol == name) { value = msg[index + 1] } });
    value
};
// A note whose /s_new never reaches the server: its expression and noteOn as
// Lua sends them, the start held back from the command's bundle
// (makeBundle(false)), as for a start with no room in the real-time pool.
// Returns the synth the engine took as started
withheldNote = { arg voice, slot;
    var bundle, synth;
    command.(\noteExpression, voice, slot, *neutralExpression);
    bundle = server.makeBundle(false, { command.(\noteOn, voice, slot, 60.0, 220.0, 1.0, 1.0) });
    synth = slotSynth.(voice, slot);
    server.sendBundle(nil, *bundle.reject({ arg msg; synth.notNil and: { msg[0] == 9 } and: { msg[2] == synth.nodeID } }));
    synth
};
// Wait, bounded, for the judgment of a note start the server never ran
// (#1420: its timer at startConfirmWait, then startJudged on a tree the
// server takes after it) to forget it: out of unconfirmedStarts, never
// kept unjudged, and no longer its slot's synth. Nothing else frees it (a
// slot's commands forget no failed start). Its own line, whose label is
// given, fails when the wait runs out. Returns whether it was forgotten
awaitJudged = { arg synth, voice, slot, label;
    var timeout = engine.startConfirmWait + 3, judged;
    judged = synth.notNil and: { h.waitFor({
        engine.unconfirmedStarts[synth].isNil and: { engine.unjudgedStarts[synth].isNil } and: { slotSynth.(voice, slot) !== synth }
    }, timeout) };
    check.(judged, "notes: %: the start the server never ran is judged on its tree and leaves unconfirmedStarts and its slot within % s (#1420; in unconfirmedStarts %, kept unjudged %, still the slot's %)".format(
        label, timeout, synth !? { engine.unconfirmedStarts[synth].notNil }, synth !? { engine.unjudgedStarts[synth].notNil },
        synth.notNil and: { slotSynth.(voice, slot) === synth }));
    judged
};
// voice on buffer slot (index slot, loaded with the stereo test file if
// empty) at scaleNote 60 and bufRate 1, running
startBufferVoice = { arg voice, slot = 0;
    if (engine.bufferFrames[slot] == 0) {
        command.(\loadBuffer, slot, h.stereoPath, 0);
        h.waitFor({ engine.bufferFrames[slot] > 0 }, 3);
    };
    command.(\setGrainSource, voice, slot + 1);
    command.(\setGrainParam, voice, \scaleNote, 60.0);
    command.(\setGrainParam, voice, \bufRate, 1.0);
    command.(\voiceOn, voice, 110.0, 0.2, 0.0, 0.1, 20.0, 1.0);
    h.awaitSync; 0.05.wait;
};
startInputVoice = { arg voice;
    command.(\setGrainSource, voice, engine.inputSource);
    command.(\voiceOn, voice, 110.0, 0.2, 0.0, 0.1, 20.0, 1.0);
    h.awaitSync; 0.05.wait;
};
// voice running on its synth source
startSynthVoice = { arg voice;
    command.(\setGrainSource, voice, 0);
    command.(\voiceOn, voice, 110.0, 0.2, 0.0, 0.1, 20.0, 1.0);
    h.awaitSync; 0.05.wait;
};
// Live and releasing extra notes, and cutting note synths, across every voice
heldCount = { state[\slots].sum({ arg slots; slots.copyToEnd(1).count({ arg record; [\live, \releasing].includes(record[\state]) }) }) };
cuttingCount = { state[\slots].sum({ arg slots; slots.copyToEnd(1).count({ arg record; record[\cutting].notNil }) }) };
// A peak meter on a voice's bus (granBuses: its voice synths', or the stage's
// mirror of its other path), at the tail of processGroup: [the probe, the
// control bus it writes], for h.measure
levelProbe = { arg voice;
    var bus = Bus.control(server, 1);
    [Synth(\strataCheckPeak, [\in, engine.granBuses[voice], \out, bus], engine.processGroup, \addToTail), bus]
};
// A note as Lua starts one: its expression (neutral unless given), then its noteOn
neutralExpression = [1.0, 1.0, 0.0, 0.0, 0.0];
playNote = { arg voice, slot, rate = 1.0, velocity = 1.0, freq = 220.0, note = 60.0, expression;
    command.(\noteExpression, voice, slot, *(expression ? neutralExpression));
    command.(\noteOn, voice, slot, note, freq, rate, velocity);
};
ownGrain = { arg voice; engine.synths[engine.grainKey(voice)] };
// The voice's extra notes' synths, live or releasing
notesOf = { arg voice; (1 .. (engine.noteSlots - 1)).collect({ arg slot; slotSynth.(voice, slot) }).reject(_.isNil) };
// Every slot as alloc leaves it: an extra slot empty, slot 0 unparked at
// the neutral expression
neutralSlots = {
    state[\slots].notNil and: { state[\slots].every({ arg slots;
        (slots.size == engine.noteSlots) and: { slots.every({ arg record, slot;
            record.notNil and: { if (slot == 0) { record[\parked] == false } {
                (record[\state] == \empty) and: { record[\synth].isNil } and: { record[\cutting].isNil } } } }) }
    }) }
};

// [synths, groups] on the server, from one /status reply
nodeCounts = {
    var condition = Condition(false), reply;
    OSCFunc({ arg msg; reply = msg; condition.test = true; condition.signal }, '/status.reply', server.addr).oneShot;
    server.sendMsg('/status');
    h.awaitReply(condition);
    reply !? { [reply[3], reply[4]] }
};

// Two records of what the commands received, key for key
sameReceived = { arg a, b;
    (a.size == b.size) and: { a.keys.every({ arg key; a[key] == b[key] }) }
};

// Runs body with the lines the engine posts for ignored commands added to
// lines, through the modulation area's postIgnored hook (the notes
// commands post through its postFastModIgnored). However body ends, an
// error included, the hook goes back to what it was (a protect, as the
// memory area's guardedHold), so the areas after this one see their lines
withIgnoredLines = { arg lines, body;
    var modulation = engine.areaState[\modulation], previous = modulation[\postIgnored];
    modulation[\postIgnored] = { arg line; lines.add(line) };
    body.protect({ modulation[\postIgnored] = previous });
};

// The area, its literals and its state as alloc leaves it
checkState = {
    var slots = state[\slots];
    check.(area.notNil and: { area[\order] == 170 }, "notes: the area runs at order 170 (got %)".format(area !? { area[\order] }));
    check.((engine.noteSlots == 8) and: { engine.notePoolMax == 16 } and: { engine.noteLag == 0.02 }
        and: { state[\pool] == 0 } and: { state[\received].isKindOf(IdentityDictionary) }
        and: { slots.size == engine.numVoices } and: { neutralSlots.value },
        "notes: the area holds no pool and an empty slot for every note of every voice, the own note unparked (noteSlots %, notePoolMax %, noteLag %, pool %, slots %)".format(
            engine.noteSlots, engine.notePoolMax, engine.noteLag, state[\pool], slots !? { slots.collect({ arg each; each.collect({ arg record;
                record !? { record[\state] ? record[\parked] } }) }) }));
};

checkSignatures = {
    var signatures = [[\noteOn, "iiffff"], [\noteOff, "iii"], [\noteExpression, "iifffff"], [\setNotePool, "i"], [\noteRegion, "iiff"]];
    check.(signatures.every({ arg pair; h.formatOf(pair[0]) == pair[1] }),
        "notes: the five commands exist with their signatures (got %)".format(signatures.collect({ arg pair; h.formatOf(pair[0]) })));
};

// 3.7's noteRegion (design §3.4, ruling 1) on the running buffer voice 1: an
// empty slot keeps its region (no node) and its next noteOn starts in it; on
// a live slot the region and a scan restart (t_scanReset) reach that note's
// synth alone; a bad command is ignored with one line. And a live slot's
// noteOn restarts its note's scan on a one-shot voice (scanMode 2) only
checkNoteRegion = {
    var voice = 1, before = h.synthNames(h.context.xg).size, kept, started, synth, other, bundle, lines = List.new, received;
    var restartOf = { arg mode;
        var sent;
        command.(\setGrainParam, voice, \scanMode, mode);
        sent = server.makeBundle(false, { command.(\noteOn, voice, 4, 62.0, 220.0, 1.0, 1.0) });
        server.sendBundle(nil, *sent);
        h.awaitSync;
        [sentValue.(sent, synth, \t_scanReset), sentValue.(sent, ownGrain.(voice), \t_scanReset)]
    };
    var restarts;
    command.(\noteRegion, voice, 4, 0.5, 0.25);
    h.awaitSync;
    kept = (slotRecord.(voice, 4) !? { arg record; record[\region] }) == [0.5, 0.25] and: { h.synthNames(h.context.xg).size == before }
        and: { slotState.(voice, 4) == \empty };
    playNote.(voice, 4);
    playNote.(voice, 5);
    h.awaitSync;
    synth = slotSynth.(voice, 4);
    other = slotSynth.(voice, 5);
    started = synth.notNil and: { near.(controlOf.(synth, \regionStart), 0.5) } and: { near.(controlOf.(synth, \regionLength), 0.25) }
        and: { controlOf.(other, \regionLength) == 0 };
    check.(kept and: { started },
        "notes: noteRegion is kept for an empty slot and a later noteOn starts in it (kept %, started %, the other note's %)".format(
            kept, [controlOf.(synth, \regionStart), controlOf.(synth, \regionLength)], controlOf.(other, \regionLength)));
    bundle = server.makeBundle(false, { command.(\noteRegion, voice, 4, 0.2, 0.1) });
    server.sendBundle(nil, *bundle);
    h.awaitSync;
    check.((sentValue.(bundle, synth, \t_scanReset) == 1) and: { near.(sentValue.(bundle, synth, \regionStart), 0.2) }
        and: { near.(sentValue.(bundle, synth, \regionLength), 0.1) } and: { sentSets.(bundle, other).isEmpty }
        and: { sentSets.(bundle, ownGrain.(voice)).isEmpty } and: { bundle.every({ arg msg; msg[0] != 9 }) },
        "notes: noteRegion on a live slot restarts that note's scan and no other's (to the note %; to another note %, to the own note %)".format(
            sentSets.(bundle, synth), sentSets.(bundle, other), sentSets.(bundle, ownGrain.(voice))));
    command.(\noteRegion, voice, 4, 1.5, -0.5);
    received = state[\received][\noteRegion];
    withIgnoredLines.(lines, {
        [[\noteRegion, voice, 0, 0.5, 0.25], [\noteRegion, voice, 8, 0.5, 0.25], [\noteRegion, voice, 4, nan, 0.25],
            [\noteRegion, voice, 4, 0.5, inf], [\noteRegion, 7, 4, 0.5, 0.25]].do({ arg call; command.(*call) });
    });
    check.((lines.size == 5) and: { lines.every({ arg line; line.beginsWith("strata: noteRegion ignored: ") }) }
        and: { received == [voice, 4, 1.0, 0.0] } and: { state[\received][\noteRegion] == received }
        and: { slotRecord.(voice, 4)[\region] == [1.0, 0.0] } and: { slotRecord.(voice, 0)[\region].isNil },
        "notes: noteRegion with slot 0, slot 8, a NaN start is ignored, one line each (lines %; received %; kept %)".format(
            lines.asArray, received, slotRecord.(voice, 4)[\region]));
    restarts = [restartOf.(2), restartOf.(0)];
    check.((restarts[0][0] == 1) and: { restarts[0][1].isNil } and: { restarts[1][0].isNil },
        "notes: a live extra slot's noteOn restarts its scan on a one-shot voice only (t_scanReset to the note and the own note, one shot %; wrap %)".format(
            restarts[0], restarts[1]));
    // A releasing note's tail stays where it was (the final review's engine
    // Minor 1): the region is kept for the slot's next start, never sent to
    // the releasing synth, which the next noteOn cuts anyway
    command.(\noteOff, voice, 4, 0);
    h.awaitSync;
    bundle = server.makeBundle(false, { command.(\noteRegion, voice, 4, 0.3, 0.1) });
    server.sendBundle(nil, *bundle);
    h.awaitSync;
    check.((slotState.(voice, 4) == \releasing) and: { sentSets.(bundle, synth).isEmpty }
        and: { slotRecord.(voice, 4)[\region] == [0.3, 0.1] },
        "notes: noteRegion on a releasing slot keeps the region and sends the releasing note nothing (state %; to the note %; kept %)".format(
            slotState.(voice, 4), sentSets.(bundle, synth), slotRecord.(voice, 4)[\region]));
    playNote.(voice, 4);
    h.awaitSync;
    check.((slotSynth.(voice, 4) != synth) and: { near.(controlOf.(slotSynth.(voice, 4), \regionStart), 0.3) }
        and: { near.(controlOf.(slotSynth.(voice, 4), \regionLength), 0.1) },
        "notes: the noteOn after a releasing slot's noteRegion starts in the kept region (got %)".format(
            [controlOf.(slotSynth.(voice, 4), \regionStart), controlOf.(slotSynth.(voice, 4), \regionLength)]));
    [4, 5].do({ arg slot; command.(\noteOff, voice, slot, 1); command.(\noteRegion, voice, slot, 0.0, 0.0) });
    h.awaitSync; 0.1.wait;
};

// 3.7's rootNote (design §4.3): the note that plays rate 1, per voice (60
// at alloc), which a held note restarted on a buffer reads (restartNotes,
// #1246): at rootNote 57 a frozen synth voice's chord switched to a buffer
// plays note 57 at rate 1
checkRootNote = {
    var voice = 3, pitches = [52, 57, 64], slots = [1, 2, 3], reference = 45, rates, alloc, lines = List.new;
    alloc = state[\rootNotes].copy;
    command.(\setNotePool, 8);
    if (engine.bufferFrames[0] == 0) { command.(\loadBuffer, 0, h.stereoPath, 0); h.awaitLoad(0) };
    startSynthVoice.(voice);
    command.(\setGrainParam, voice, \freeze, 1.0); h.awaitSync;
    pitches.do({ arg pitch, index;
        playNote.(voice, slots[index], 2 ** ((pitch - reference) / 12), 1.0, pitch.midicps, pitch.asFloat) });
    command.(\setGrainParam, voice, \rootNote, 57.0);
    command.(\setGrainSource, voice, 1);
    h.awaitSync;
    rates = slots.collect({ arg slot; controlOf.(slotSynth.(voice, slot), \bufRate) });
    check.((alloc == (60 ! engine.numVoices)) and: { state[\rootNotes][voice] == 57 } and: { engine.grainControls[voice][\rootNote].isNil }
        and: { rates.every({ arg rate, index; near.(rate, 2 ** ((pitches[index] - 57) / 12)) }) },
        "notes: rootNote 57 makes a note restarted on a buffer play note 57 at rate 1 (at alloc %; the notes' bufRate %)".format(
            alloc, rates));
    // a non-finite root note is ignored with one line, the kept one stays
    withIgnoredLines.(lines, {
        [nan, inf, inf.neg].do({ arg value; command.(\setGrainParam, voice, \rootNote, value) });
    });
    check.((lines.size == 3) and: { lines.every({ arg line; line.beginsWith("strata: setGrainParam ignored: ") }) }
        and: { state[\rootNotes][voice] == 57 } and: { engine.grainControls[voice][\rootNote].isNil },
        "notes: a non-finite rootNote is ignored with one line and the root note stays (lines %; kept %)".format(
            lines.asArray, state[\rootNotes][voice]));
    command.(\setGrainParam, voice, \rootNote, 60.0);
    h.stopAllVoices;
};

// 3.9 (#958): a rootNote that moves the voice's root re-derives each held
// buffer or input extra note's rate from its kept note (absoluteNoteRate)
// and sets it on the note's synth, with no node created or cut and no
// accent or trigger sent: buffer voice 1 holds notes 64 and 67, has a
// releasing note (71) and a cutting one (72), and input voice 2 holds note
// 64, at root 60; then each root moves by 9. The releasing and cutting
// synths, both voices' own grain synths and a synth voice's note (it plays
// its freq) get no set, and a rootNote of the root the voice has sends the
// held notes nothing
checkHeldNoteRoot = {
    var buffer = 1, input = 2, synthVoice = 3, pitches = [64, 67], before, kept, bundle, again, synthNote, rates, shifts;
    var releasing, cutting, untouched, struck, problems = List.new, appeared, gone;
    var nodeIDs = { h.synthTree(h.context.xg).collect({ arg node; node[\id] }).asSet };
    var heldSynths = { [slotSynth.(buffer, 1), slotSynth.(buffer, 2), slotSynth.(input, 1)] };
    var root = 69;
    // the names a bundle's sets give a synth
    var setNames = { arg messages, synth;
        sentSets.(messages, synth).collect({ arg msg; (2, 4 .. (msg.size - 2)).collect({ arg index; msg[index].asSymbol }) }).flatten
    };
    command.(\setNotePool, 8);
    startBufferVoice.(buffer);
    startInputVoice.(input);
    startSynthVoice.(synthVoice);
    pitches.do({ arg pitch, index; playNote.(buffer, index + 1, 2 ** ((pitch - 60) / 12), 1.0, pitch.midicps, pitch.asFloat) });
    playNote.(buffer, 3, 2 ** ((71 - 60) / 12), 1.0, 71.midicps, 71.0);
    playNote.(buffer, 4, 2 ** ((72 - 60) / 12), 1.0, 72.midicps, 72.0);
    playNote.(input, 1, 2 ** ((64 - 60) / 12), 1.0, 64.midicps, 64.0);
    playNote.(synthVoice, 1, 1.0, 1.0, 64.midicps, 64.0);
    h.awaitSync; 0.05.wait;
    command.(\noteOff, buffer, 3, 0);
    command.(\noteOff, buffer, 4, 1);
    releasing = slotSynth.(buffer, 3);
    cutting = slotCutting.(buffer, 4);
    kept = heldSynths.value;
    synthNote = slotSynth.(synthVoice, 1);
    untouched = [releasing, cutting, ownGrain.(buffer), ownGrain.(input), synthNote];
    before = nodeIDs.value;
    bundle = server.makeBundle(nil, {
        [buffer, input, synthVoice].do({ arg voice; command.(\setGrainParam, voice, \rootNote, root.asFloat) });
    });
    h.awaitSync; 0.05.wait;
    rates = [1, 2].collect({ arg slot; controlOf.(slotSynth.(buffer, slot), \bufRate) });
    shifts = [controlOf.(slotSynth.(input, 1), \pitchShift)];
    struck = kept.collect({ arg synth; setNames.(bundle, synth).select({ arg name; #[\t_accent, \t_trig].includes(name) }) }).flatten;
    if (kept.every(_.notNil).not) { problems.add("a held note has no synth") };
    if (untouched.every(_.notNil).not or: { slotState.(buffer, 3) != \releasing }) {
        problems.add("the releasing note, the cutting synth, an own grain synth or the synth voice's note is missing (%)".format(untouched))
    };
    if (heldSynths.value.every({ arg synth, index; synth === kept[index] }).not) { problems.add("a held note's synth changed") };
    // no node new since the move, none started in its bundle, and none gone
    // but the cutting synth, whose kill fade may end meanwhile
    appeared = nodeIDs.value - before;
    gone = before - nodeIDs.value - [cutting !? { cutting.nodeID }].asSet;
    if (appeared.notEmpty or: { gone.notEmpty }) { problems.add("nodes started % and ended %".format(appeared, gone)) };
    if (bundle.any({ arg msg; (msg[0] == 9) or: { msg[0] == '/s_new' } })) { problems.add("the bundle starts a node") };
    if (rates.every({ arg rate, index; near.(rate, 2 ** ((pitches[index] - root) / 12)) }).not
        or: { near.(shifts[0], 2 ** ((64 - root) / 12)).not }
        or: { [1, 2].every({ arg slot; near.(slotRecord.(buffer, slot)[\rate], 2 ** ((pitches[slot - 1] - root) / 12)) }).not }) {
        problems.add("bufRate % against %, pitchShift % against %".format(rates.collect({ arg rate; rate !? { rate.round(0.0001) } }),
            pitches.collect({ arg pitch; (2 ** ((pitch - root) / 12)).round(0.0001) }), shifts, (2 ** ((64 - root) / 12)).round(0.0001)))
    };
    if (struck.notEmpty) { problems.add("the held notes were sent %".format(struck)) };
    untouched.do({ arg synth, index;
        if (synth.notNil and: { sentSets.(bundle, synth).notEmpty }) {
            problems.add("% got %".format(#["the releasing note", "the cutting synth", "the buffer voice's own grain synth",
                "the input voice's own grain synth", "the synth voice's note"][index], setNames.(bundle, synth)))
        };
    });
    check.(problems.isEmpty,
        "notes: a held buffer or input note follows its voice's root, by a set on its own synth (#958; problems %)".format(problems.asArray));
    again = server.makeBundle(nil, { command.(\setGrainParam, buffer, \rootNote, root.asFloat) });
    check.(kept.every(_.notNil) and: { kept.every({ arg synth; sentSets.(again, synth).isEmpty }) },
        "notes: a rootNote of the root the voice has sends its held notes nothing (#958; % messages)".format(again.size));
    [buffer, input, synthVoice].do({ arg voice; command.(\setGrainParam, voice, \rootNote, 60.0) });
    h.stopAllVoices;
};

// The sub-case of #958: a frozen synth voice's chord, switched to a keyed
// slot, restarts at the root the voice had (restartNotes: Lua's rootNote
// comes after setGrainSource); once rootNote 51 arrives each note
// plays its pitch against 51, on the synths the switch started
checkStreamNoteRoot = {
    var voice = 3, reference = 45, pitches = [52, 57, 64], slots = [1, 2, 3], switched, after, kept;
    command.(\setNotePool, 8);
    if (engine.bufferFrames[0] == 0) { command.(\loadBuffer, 0, h.stereoPath, 0); h.awaitLoad(0) };
    startSynthVoice.(voice);
    command.(\setGrainParam, voice, \freeze, 1.0); h.awaitSync;
    pitches.do({ arg pitch, index;
        playNote.(voice, slots[index], 2 ** ((pitch - reference) / 12), 1.0, pitch.midicps, pitch.asFloat) });
    h.awaitSync;
    command.(\setGrainSource, voice, 1);
    h.awaitSync; 0.05.wait;
    switched = slots.collect({ arg slot; controlOf.(slotSynth.(voice, slot), \bufRate) });
    kept = slots.collect({ arg slot; slotSynth.(voice, slot) });
    command.(\setGrainParam, voice, \rootNote, 51.0);
    h.awaitSync; 0.05.wait;
    after = slots.collect({ arg slot; controlOf.(slotSynth.(voice, slot), \bufRate) });
    check.(switched.every({ arg rate, index; near.(rate, 2 ** ((pitches[index] - 60) / 12)) })
        and: { after.every({ arg rate, index; near.(rate, 2 ** ((pitches[index] - 51) / 12)) }) }
        and: { slots.every({ arg slot, index; kept[index].notNil and: { slotSynth.(voice, slot) === kept[index] } }) },
        "notes: a stream note that left a frozen voice for a keyed slot plays against the slot's root once rootNote arrives (#958; bufRate % at the switch, % after rootNote 51, against %)".format(
            switched.collect({ arg rate; rate !? { rate.round(0.0001) } }), after.collect({ arg rate; rate !? { rate.round(0.0001) } }),
            pitches.collect({ arg pitch; (2 ** ((pitch - 51) / 12)).round(0.0001) })));
    command.(\setGrainParam, voice, \rootNote, 60.0);
    h.stopAllVoices;
};

// 3.9 (#1002): a note outside 0-127 keeps its rate. noteOn's note carries
// the pitch Lua played, clipped to -24 to 151 (every root Lua sends,
// 0-127, widened by the rate's 24 semitones each way), so the rate the
// engine derives from it (absoluteNoteRate) is note_values' rate. The pool
// ends as the check found it. Each pitch, 132 against root
// 110 and -5 against root 10, through both derivations: a held note at a
// moved root (notesFollowRoot: the issue's example, 132 held on the input,
// then the voice switched to a slot whose key is 110; and -5 held on a
// buffer, then root 10), and a ring-stream note leaving its frozen voice
// for a buffer at the voice's root (restartNotes). 3.563595 and 0.420448 are
// Lua's; from a note clipped to 0-127 the engine gave 2.669680 and 0.561231
checkNoteRange = {
    var input = 1, buffer = 2, stream = [3, 4], high = 132, low = -5, problems = List.new, pool = state[\pool];
    var expected = { arg pitch, root; (2 ** ((pitch - root) / 12)).clip(0.25, 4) };
    // the slot's kept rate and its synth's bufRate, against Lua's rate
    var agrees = { arg what, voice, rate;
        var kept = slotRecord.(voice, 1) !? { arg record; record[\rate] }, played = controlOf.(slotSynth.(voice, 1), \bufRate);
        if ((near.(kept, rate, 0.000001) and: { near.(played, rate) }).not) {
            problems.add("% kept % and played %, not %".format(what, kept, played, rate))
        };
    };
    command.(\setNotePool, 8);
    if (engine.bufferFrames[0] == 0) { command.(\loadBuffer, 0, h.stereoPath, 0); h.awaitLoad(0) };
    // held notes at a moved root (notesFollowRoot)
    startInputVoice.(input);
    playNote.(input, 1, 4.0, 1.0, 2000.0, high.asFloat);
    command.(\setGrainSource, input, 1);
    command.(\setGrainParam, input, \rootNote, 110.0);
    startBufferVoice.(buffer);
    playNote.(buffer, 1, 0.25, 1.0, 20.0, low.asFloat);
    command.(\setGrainParam, buffer, \rootNote, 10.0);
    h.awaitSync; 0.05.wait;
    agrees.("132 held on the input, switched to key 110", input, 3.563595);
    agrees.("-5 held on a buffer at root 10", buffer, 0.420448);
    // ring-stream notes leaving their frozen voices at the voice's root (restartNotes)
    [[stream[0], high, 110.0], [stream[1], low, 10.0]].do({ arg entry;
        command.(\setGrainParam, entry[0], \rootNote, entry[2]);
        startSynthVoice.(entry[0]);
        command.(\setGrainParam, entry[0], \freeze, 1.0); h.awaitSync;
        playNote.(entry[0], 1, if (entry[1] > 0) { 4.0 } { 0.25 }, 1.0, if (entry[1] > 0) { 2000.0 } { 20.0 }, entry[1].asFloat);
        h.awaitSync;
        command.(\setGrainSource, entry[0], 1);
    });
    h.awaitSync; 0.05.wait;
    agrees.("a stream note of 132 leaving at root 110", stream[0], expected.(high, 110));
    agrees.("a stream note of -5 leaving at root 10", stream[1], expected.(low, 10));
    check.(problems.isEmpty and: { near.(expected.(high, 110), 3.563595) } and: { near.(expected.(low, 10), 0.420448) },
        "notes: a note outside 0-127 keeps Lua's rate at a moved root and leaving a stream (#1002; problems %)".format(problems.asArray));
    ([input, buffer] ++ stream).do({ arg voice; command.(\setGrainParam, voice, \rootNote, 60.0) });
    h.stopAllVoices;
    command.(\setNotePool, pool);
};

// Each command, with valid arguments, to a running voice with the pool
// empty: the server's node count is the same after each, and the extra
// note, which the empty pool has no room for, is refused with one line
checkNoNodes = {
    var calls = [
        [\noteOn, 0, 1, 60.0, 440.0, 1.0, 1.0],
        [\noteExpression, 0, 1, 2.0, 0.5, 0.25, -0.25, 0.5],
        [\noteOff, 0, 1, 0],
        [\noteOff, 0, 2, 1],
        [\noteOn, 0, 0, 62.0, 220.0, 0.5, 0.8],
        [\setNotePool, 8],
        [\setNotePool, 0]
    ];
    var before, counts = List.new, lines = List.new;
    command.(\voiceOn, 0, 110.0, 0.2, 0.0, 0.1, 20.0, 1.0);
    h.awaitSync; 0.3.wait;
    before = nodeCounts.value;
    withIgnoredLines.(lines, {
        calls.do({ arg call;
            command.(*call);
            h.awaitSync; 0.05.wait;
            counts.add(nodeCounts.value);
        });
    });
    check.(before.notNil and: { engine.voiceRunning(0) } and: { counts.every({ arg each; each == before }) },
        "notes: with the pool empty no command creates a node (synths and groups before %, after each %)".format(before, counts.asArray));
    check.((lines.size == 1) and: { lines.first.beginsWith("strata: noteOn ignored: ") },
        "notes: an extra note the empty pool has no room for is refused with one line (%)".format(lines.asArray));
    command.(\noteExpression, 0, 1, *neutralExpression);
    h.stopAllVoices;
};

// The valid calls: each is recorded with its continuous arguments clipped
// (an out-of-range continuous value is clipped, never ignored)
checkRecorded = {
    // [the call, what the command records]
    var calls = [
        [[\noteOn, 6, 7, 127.0, 20000.0, 4.0, 1.0], [6, 7, 127.0, 20000.0, 4.0, 1.0]],
        [[\noteOn, 0, 0, 0.0, 8.0, 0.25, 0.0], [0, 0, 0.0, 8.0, 0.25, 0.0]],
        // 3.9 (#1002): the note is clipped to -24 to 151, not 0-127
        [[\noteOn, 5, 2, 151.0, 2000.0, 4.0, 1.0], [5, 2, 151.0, 2000.0, 4.0, 1.0]],
        [[\noteOn, 5, 2, -24.0, 20.0, 0.25, 1.0], [5, 2, -24.0, 20.0, 0.25, 1.0]],
        [[\noteOn, 3, 4, 152.0, 7.0, 0.2, 1.5], [3, 4, 151.0, 8.0, 0.25, 1.0]],
        [[\noteOn, 3, 4, -25.0, 20001.0, 4.1, -0.5], [3, 4, -24.0, 20000.0, 4.0, 0.0]],
        [[\noteOff, 0, 0, 0], [0, 0, 0]],
        [[\noteOff, 6, 7, 1], [6, 7, 1]],
        [[\noteExpression, 6, 7, 16.0, 2.0, 1.0, -1.0, 1.0], [6, 7, 16.0, 2.0, 1.0, -1.0, 1.0]],
        [[\noteExpression, 0, 0, 0.0625, 0.0, 0.0, 0.0, 0.0], [0, 0, 0.0625, 0.0, 0.0, 0.0, 0.0]],
        [[\noteExpression, 2, 3, 0.05, 2.5, 1.5, -1.5, 2.0], [2, 3, 0.0625, 2.0, 1.0, -1.0, 1.0]],
        [[\noteExpression, 2, 3, 17.0, -0.5, -1.5, 1.5, -2.0], [2, 3, 16.0, 0.0, -1.0, 1.0, -1.0]],
        [[\setNotePool, 16], [16]],
        [[\setNotePool, 0], [0]]
    ];
    // (the notes go to stopped voices, which refuse an extra note with a
    // line: the lines are taken, and the slots' expressions put back)
    var recorded;
    withIgnoredLines.(List.new, {
        recorded = calls.collect({ arg call;
            command.(*call[0]);
            state[\received][call[0][0]] == call[1]
        });
    });
    check.(recorded.every(_ == true),
        "notes: each command records its arguments, the continuous ones clipped (wrong: %)".format(
            calls.select({ arg call, index; recorded[index].not }).collect({ arg call; [call[0], state[\received][call[0][0]]] })));
    [[6, 7], [0, 0], [2, 3]].do({ arg pair; command.(\noteExpression, pair[0], pair[1], *neutralExpression) });
    command.(\voiceOn, 0, 110.0, 0.2, 0.0, 0.1, 20.0, 1.0);  // unparks voice 0's own note (noteOff 0, 0 parked it)
    h.stopAllVoices;
};

// Step 1's out-of-range indices and non-finite values, and the other
// bounds: each posts one line, records nothing and creates no node
checkIgnored = {
    var on = { arg voice, slot; [\noteOn, voice, slot, 60.0, 440.0, 1.0, 1.0] };
    var expression = { arg voice, slot; [\noteExpression, voice, slot, 1.0, 1.0, 0.0, 0.0, 0.0] };
    var bad = [
        on.(7, 1), on.(-1, 1), on.(0, 8), on.(0, -1), on.(0.5, 1), on.(0, 1.5),
        [\noteOn, 0, 1, nan, 440.0, 1.0, 1.0], [\noteOn, 0, 1, 60.0, nan, 1.0, 1.0], [\noteOn, 0, 1, 60.0, 440.0, nan, 1.0],
        [\noteOn, 0, 1, 60.0, 440.0, 1.0, nan], [\noteOn, 0, 1, 60.0, inf, 1.0, 1.0], [\noteOn, 0, 1, inf.neg, 440.0, 1.0, 1.0],
        [\noteOff, 7, 0, 0], [\noteOff, -1, 0, 0], [\noteOff, 0, 8, 0], [\noteOff, 0, -1, 0], [\noteOff, 0, 1, 2], [\noteOff, 0, 1, -1],
        expression.(7, 1), expression.(-1, 1), expression.(0, 8), expression.(0, -1),
        [\noteExpression, 0, 1, nan, 1.0, 0.0, 0.0, 0.0], [\noteExpression, 0, 1, 1.0, nan, 0.0, 0.0, 0.0],
        [\noteExpression, 0, 1, 1.0, 1.0, nan, 0.0, 0.0], [\noteExpression, 0, 1, 1.0, 1.0, 0.0, nan, 0.0],
        [\noteExpression, 0, 1, 1.0, 1.0, 0.0, 0.0, nan], [\noteExpression, 0, 1, inf, 1.0, 0.0, 0.0, 0.0],
        [\setNotePool, 17], [\setNotePool, -1], [\setNotePool, 0.5]
    ];
    var ignoredLines = List.new;
    var kept = state[\received].deepCopy, keptPool = state[\pool], before = nodeCounts.value, lines = List.new, unchanged = List.new;
    withIgnoredLines.(ignoredLines, {
        bad.do({ arg call;
            var count = ignoredLines.size;
            command.(*call);
            lines.add(ignoredLines.copyToEnd(count));
            unchanged.add(sameReceived.(state[\received], kept) and: { state[\pool] == keptPool });
        });
        h.awaitSync;
    });
    check.(unchanged.every(_ == true) and: { lines.every({ arg each; each.size == 1 }) } and: { nodeCounts.value == before }
        and: { bad.every({ arg call, index; lines[index].first !? { arg line;
            line.beginsWith("strata: % ignored: ".format(call[0])) } ? false }) },
        "notes: out-of-range indices and non-finite values are ignored, one line each (changed by %; lines per call %; first %)".format(
            bad.select({ arg call, index; unchanged[index].not }), lines.collect(_.size).asSet.asArray, ignoredLines.first));
};

// An error while the check holds the hook still gives it back, so the
// areas after this one see their ignored lines: a deliberate error inside
// withIgnoredLines (caught here), then the hook must be what it was
checkHookRestored = {
    var modulation = engine.areaState[\modulation], before = modulation[\postIgnored], caught = false;
    try {
        withIgnoredLines.(List.new, { Error("notes check: a deliberate error while the hook is held").throw })
    } { caught = true };
    check.(caught and: { modulation[\postIgnored] === before },
        "notes: an error while the check holds the ignored-lines hook still gives it back (caught %, hook given back %)".format(
            caught, modulation[\postIgnored] === before));
    modulation[\postIgnored] = before;
};

// setNotePool keeps the size it is sent, 0 to notePoolMax, and an ignored
// one leaves it
checkPool = {
    var pools = List.new;
    [5, 17, 16, -1, 0].do({ arg size;
        command.(\setNotePool, size);
        pools.add(state[\pool]);
    });
    check.(pools.asArray == [5, 5, 16, 16, 0],
        "notes: setNotePool keeps the size (after 5, 17, 16, -1 and 0: %)".format(pools.asArray));
};

// A buffer voice's extra note: one \strataGrainBuf of its own at the head of
// the voice's mix group, playing the note's rate as its bufRate with a
// scaleNote of its own; a noteOn on the live slot re-pitches and accents it
// (t_accent at its velocity) without a node; a noteOff releases it (it
// frees after the grain release, 2 s), one with cut 1 frees it in the kill
// fade. The voice (1) is on slot 1 (index 0)
checkBufferNotes = {
    var voice = 1, group, nodes, own, synth, before, bundle, released, cutGone, tail;
    var grainBufName = "\\strataGrainBuf";
    startBufferVoice.(voice);
    command.(\setNotePool, 8);
    own = ownGrain.(voice);
    group = engine.voiceMixGroup(voice);
    playNote.(voice, 1, 1.5, 0.8, 392.0, 67.0);
    h.awaitSync;
    synth = slotSynth.(voice, 1);
    nodes = h.synthTree(group);
    check.((slotState.(voice, 1) == \live) and: { synth.notNil } and: { nodes.first.notNil }
        and: { nodes.first[\def] == \strataGrainBuf } and: { nodes.first[\id] == synth.nodeID }
        and: { near.(nodes.first[\controls][\bufRate], 1.5) } and: { near.(nodes.first[\controls][\scaleNote], 60 + 1.5.ratiomidi) }
        and: { near.(nodes.first[\controls][\velocity], 0.8) }
        and: { nodes.count({ arg node; node[\def] == \strataGrainBuf }) == 2 } and: { near.(controlOf.(own, \bufRate), 1.0) }
        and: { near.(controlOf.(own, \scaleNote), 60) },
        "notes: noteOn on an empty slot of a buffer voice starts one % at the head of its mix group, with its own bufRate and scaleNote (state %, first node %, grain bufs %)".format(
            grainBufName, slotState.(voice, 1), nodes.first !? { arg node; [node[\def], node[\controls][\bufRate], node[\controls][\scaleNote]] },
            nodes.count({ arg node; node[\def] == \strataGrainBuf })));

    before = h.synthNames(h.context.xg).size;
    bundle = server.makeBundle(false, { command.(\noteOn, voice, 1, 72.0, 523.0, 2.0, 0.5) });
    server.sendBundle(nil, *bundle);
    h.awaitSync;
    check.((slotSynth.(voice, 1) === synth) and: { h.synthNames(h.context.xg).size == before }
        and: { sentValue.(bundle, synth, \t_accent) == 1 } and: { near.(sentValue.(bundle, synth, \velocity), 0.5) }
        and: { near.(controlOf.(synth, \bufRate), 2.0) } and: { near.(controlOf.(synth, \scaleNote), 72) }
        and: { bundle.every({ arg msg; msg[0] != 9 }) },
        "notes: noteOn on a live slot sets its pitch, fires its accent and creates no node (same synth %, nodes % then %, sent %)".format(
            slotSynth.(voice, 1) === synth, before, h.synthNames(h.context.xg).size, sentSets.(bundle, synth)));

    command.(\noteOff, voice, 1, 0);
    h.awaitSync; 0.5.wait;
    released = (slotState.(voice, 1) == \releasing) and: { synth.isPlaying } and: { controlOf.(synth, \gate) == 0 };
    tail = h.waitFor({ slotState.(voice, 1) == \empty }, 3);
    playNote.(voice, 2, 1.0);
    h.awaitSync; 0.1.wait;
    synth = slotSynth.(voice, 2);
    command.(\noteOff, voice, 2, 1);
    0.1.wait; h.awaitSync;
    cutGone = synth.notNil and: { synth.isPlaying.not } and: { slotState.(voice, 2) == \empty } and: { slotCutting.(voice, 2).isNil }
        and: { h.synthNames(group).count({ arg name; name == \strataGrainBuf }) == 1 };
    check.(released and: { tail } and: { slotSynth.(voice, 1).isNil } and: { cutGone },
        "notes: noteOff releases a note, which frees after its release; noteOff with cut 1 frees it within 0.1 s (released %, freed %, cut %)".format(
            released, tail, cutGone));
};

// A hundred noteOn and noteOff pairs 5 ms apart on one slot of the buffer
// voice: each noteOn meets the slot releasing, cuts the tail and starts a
// new synth. After every command the engine tracks at most the slot's
// synth and one cutting synth, and the server (one /g_queryTree with
// controls) runs at most one live (gate 1, kill 0) and one cutting (kill 1)
// note synth for it, at most two in all
checkSlotChurn = {
    var voice = 1, slot = 3, own = ownGrain.(voice), group = engine.voiceMixGroup(voice);
    var tracked = 0, live = 0, cutting = 0, all = 0;
    100.do({
        [{ command.(\noteOn, voice, slot, 60.0, 220.0, 1.0, 1.0) }, { command.(\noteOff, voice, slot, 0) }].do({ arg send;
            var nodes;
            send.value;
            tracked = max(tracked, [slotSynth.(voice, slot), slotCutting.(voice, slot)].count(_.notNil));
            h.awaitSync;
            nodes = h.synthTree(group).select({ arg node; (node[\def] == \strataGrainBuf) and: { own.isNil or: { node[\id] != own.nodeID } } });
            all = max(all, nodes.size);
            live = max(live, nodes.count({ arg node; (node[\controls][\gate] > 0) and: { node[\controls][\kill] == 0 } }));
            cutting = max(cutting, nodes.count({ arg node; node[\controls][\kill] > 0 }));
            0.005.wait;
        });
    });
    check.((tracked <= 2) and: { tracked >= 1 } and: { live <= 1 } and: { cutting <= 1 } and: { all <= 2 } and: { all >= 1 }
        and: { slotState.(voice, slot) == \releasing },
        "notes: noteOn on a releasing slot cuts the tail and starts a new synth; the slot never holds two live synths (at most % tracked, on the server % live, % cutting, % in all)".format(
            tracked, live, cutting, all));
    command.(\noteOff, voice, slot, 1);
    h.awaitSync;
};

// An input voice's extra note: a \strataGrainRing of its own at the head of
// the voice's mix group, reading the input ring and playing the note's rate
// as its pitchShift, mapped to its voice in ringReaders
checkInputNote = {
    var voice = 2, synth, nodes, ring = engine.ringBuffersFor(voice, engine.inputSource);
    var grainRingName = "\\strataGrainRing";
    startInputVoice.(voice);
    playNote.(voice, 1, 1.5);
    h.awaitSync;
    synth = slotSynth.(voice, 1);
    nodes = h.synthTree(engine.voiceMixGroup(voice));
    check.(synth.notNil and: { nodes.first.notNil } and: { nodes.first[\id] == synth.nodeID }
        and: { nodes.first[\def] == \strataGrainRing } and: { near.(nodes.first[\controls][\pitchShift], 1.5) }
        and: { near.(controlOf.(ownGrain.(voice), \pitchShift), 1.0) }
        and: { nodes.first[\controls][\bufL] == ring[0].bufnum }
        and: { nodes.first[\controls][\out] == engine.voicePathBus(voice, engine.inputSource).index }
        and: { engine.ringReaders[synth] == voice },
        "notes: an input voice's note is a % with its own pitchShift (first node %)".format(grainRingName,
            nodes.first !? { arg node; [node[\def], node[\controls][\pitchShift], node[\controls][\bufL]] }));
};

// A voice-wide grain param (grainSize; pitchShift on a buffer voice; the
// window shape; the voice's pan, a voice-level grain control; an
// input voice's history; a buffer voice's t_scanReset, never stored)
// reaches the own grain synth and every live note of the voice; bufRate
// only the own note's (each note keeps its own, with its own scaleNote,
// which a new scaleNote moves by the note's rate); an input voice's
// pitchShift only its own note's; retrigger sends t_trig to every grain
// synth of the voice
checkGrainFanOut = {
    var buffer = 1, input = 2, ownBuffer = ownGrain.(buffer), ownInput = ownGrain.(input), notes, inputNote, bundle, synths, ok, scanReset;
    playNote.(buffer, 1, 1.5);
    playNote.(buffer, 2, 2.0);
    h.awaitSync;
    notes = [slotSynth.(buffer, 1), slotSynth.(buffer, 2)];
    inputNote = slotSynth.(input, 1);
    command.(\setGrainParam, buffer, \grainSize, 0.3);
    command.(\setGrainParam, buffer, \pitchShift, 1.25);
    command.(\setGrainParam, buffer, \windowShape, 0.75);
    command.(\setVoiceParam, buffer, \pan, 0.25);
    command.(\setGrainParam, buffer, \bufRate, 0.5);
    command.(\setGrainParam, buffer, \scaleNote, 62.0);
    command.(\setGrainParam, input, \pitchShift, 0.75);
    command.(\setGrainParam, input, \grainSize, 0.2);
    command.(\setGrainParam, input, \history, 0.5);
    h.awaitSync;
    scanReset = server.makeBundle(false, { command.(\setGrainParam, buffer, \t_scanReset, 1.0) });
    server.sendBundle(nil, *scanReset);
    h.awaitSync;
    synths = [ownBuffer] ++ notes;
    ok = notes.every(_.notNil) and: { inputNote.notNil }
        and: { synths.every({ arg synth; near.(controlOf.(synth, \grainSize), 0.3) and: { near.(controlOf.(synth, \pitchShift), 1.25) }
            and: { near.(controlOf.(synth, \windowShape), 0.75) } and: { near.(controlOf.(synth, \pan), 0.25) } }) }
        and: { near.(controlOf.(ownBuffer, \bufRate), 0.5) } and: { near.(controlOf.(ownBuffer, \scaleNote), 62 + 0.5.ratiomidi) }
        and: { near.(controlOf.(notes[0], \bufRate), 1.5) } and: { near.(controlOf.(notes[0], \scaleNote), 62 + 1.5.ratiomidi) }
        and: { near.(controlOf.(notes[1], \bufRate), 2.0) } and: { near.(controlOf.(notes[1], \scaleNote), 74) }
        and: { near.(controlOf.(ownInput, \pitchShift), 0.75) } and: { near.(controlOf.(inputNote, \pitchShift), 1.5) }
        and: { near.(controlOf.(ownInput, \grainSize), 0.2) } and: { near.(controlOf.(inputNote, \grainSize), 0.2) }
        and: { near.(controlOf.(ownInput, \history), 0.5) } and: { near.(controlOf.(inputNote, \history), 0.5) }
        and: { synths.every({ arg synth; sentValue.(scanReset, synth, \t_scanReset) == 1 }) };
    bundle = server.makeBundle(false, { command.(\retrigger, buffer, 0.7) });
    server.sendBundle(nil, *bundle);
    h.awaitSync;
    check.(ok and: { synths.every({ arg synth; sentValue.(bundle, synth, \t_trig) == 1 }) },
        "notes: a voice-wide grain param reaches every note of the voice, and bufRate only its own note (buffer notes' bufRate %, scaleNote %, grainSize %; input note's pitchShift %; retrigger's t_trig %)".format(
            notes.collect({ arg synth; controlOf.(synth, \bufRate) }), notes.collect({ arg synth; controlOf.(synth, \scaleNote) }),
            synths.collect({ arg synth; controlOf.(synth, \grainSize) }), controlOf.(inputNote, \pitchShift),
            synths.collect({ arg synth; sentValue.(bundle, synth, \t_trig) })));
    [1, 2].do({ arg slot; command.(\noteOff, buffer, slot, 1) });
    command.(\noteOff, input, 1, 1);
    command.(\setGrainParam, buffer, \pitchShift, 1.0);
    command.(\setGrainParam, buffer, \bufRate, 1.0);
    command.(\setGrainParam, buffer, \scaleNote, 60.0);
    command.(\setVoiceParam, buffer, \pan, 0.0);
    command.(\setGrainParam, input, \history, 0.0);
    h.awaitSync; 0.1.wait;
};

// An empty slot keeps the expression it is sent (no node), and its next
// noteOn starts with it; a live note's expression is set on its synth at
// once (a grain note takes bend, amp, position and size; main is a voice
// synth note's)
checkExpression = {
    var voice = 1, slot = 4, before = h.synthNames(h.context.xg).size, synth, kept, started, live;
    command.(\noteExpression, voice, slot, 2.0, 0.5, 0.25, -0.25, 0.5);
    h.awaitSync;
    kept = (slotRecord.(voice, slot) !? { arg record; record[\expression] } ? ()) ;
    kept = (kept[\bend] == 2.0) and: { kept[\amp] == 0.5 } and: { kept[\position] == 0.25 } and: { kept[\size] == -0.25 }
        and: { kept[\main] == 0.5 } and: { h.synthNames(h.context.xg).size == before };
    command.(\noteOn, voice, slot, 60.0, 220.0, 1.0, 1.0);
    h.awaitSync;
    synth = slotSynth.(voice, slot);
    started = synth.notNil and: { near.(controlOf.(synth, \noteBend), 2.0) } and: { near.(controlOf.(synth, \noteAmp), 0.5) }
        and: { near.(controlOf.(synth, \notePos), 0.25) } and: { near.(controlOf.(synth, \noteSize), -0.25) };
    check.(kept and: { started },
        "notes: noteExpression is kept for an empty slot and a later noteOn starts with it (kept %, started %)".format(kept, started));
    command.(\noteExpression, voice, slot, 0.5, 1.5, -0.5, 0.5, 0.0);
    h.awaitSync;
    live = [\noteBend, \noteAmp, \notePos, \noteSize].collect({ arg name; controlOf.(synth, name) });
    check.(synth.notNil and: { [live, [0.5, 1.5, -0.5, 0.5]].flop.every({ arg pair; near.(pair[0], pair[1]) }) },
        "notes: noteExpression reaches a live note within one block (noteBend, noteAmp, notePos, noteSize: %)".format(live));
    command.(\noteOff, voice, slot, 1);
    command.(\noteExpression, voice, slot, *neutralExpression);
    h.awaitSync; 0.1.wait;
};

// A note whose /s_new never reached the server (held back from the
// command's bundle, makeBundle(false), as for a start with no room in the
// pool: for sclang the same, with no FAILURE line) is live for the engine
// until its judgment (#1420: its timer at startConfirmWait, then
// startJudged on the server's tree, which lacks it) frees it and empties
// its slot; the slot's commands forget nothing. The check waits for that
// (awaitJudged), then the slot's next noteOn starts a new synth, and a
// noteOff finds the slot empty and does nothing. A noteOff on an empty
// slot, released or cut, sends the server nothing it fails on (no /fail)
checkFailedNoteStart = {
    var voice = 1, fails = List.new, watcher = OSCFunc({ arg msg; fails.add(msg.copyRange(1, 2)) }, '/fail', server.addr);
    var withheld = { arg slot;
        var bundle, synth;
        command.(\noteExpression, voice, slot, *neutralExpression);
        bundle = server.makeBundle(false, { command.(\noteOn, voice, slot, 60.0, 220.0, 1.0, 1.0) });
        synth = slotSynth.(voice, slot);
        server.sendBundle(nil, *bundle.reject({ arg msg; synth.notNil and: { msg[0] == 9 } and: { msg[2] == synth.nodeID } }));
        h.awaitSync;
        synth
    };
    var unstarted, restarted, onServer, forgotten;
    unstarted = withheld.(5);
    awaitJudged.(unstarted, voice, 5, "before a noteOn on its slot");
    command.(\noteOn, voice, 5, 60.0, 220.0, 1.0, 1.0);
    h.awaitSync; 0.05.wait;
    restarted = slotSynth.(voice, 5);
    onServer = restarted.notNil and: { h.synthTree(engine.voiceMixGroup(voice)).any({ arg node; node[\id] == restarted.nodeID }) };
    unstarted = withheld.(6);
    awaitJudged.(unstarted, voice, 6, "before a noteOff on its slot");
    command.(\noteOff, voice, 6, 0);
    h.awaitSync;
    forgotten = (slotState.(voice, 6) == \empty) and: { slotSynth.(voice, 6).isNil } and: { engine.unconfirmedStarts[unstarted].isNil };
    command.(\noteOff, voice, 7, 0);
    command.(\noteOff, voice, 7, 1);
    h.awaitSync; 0.1.wait;
    check.(unstarted.notNil and: { restarted.notNil } and: { restarted !== unstarted } and: { onServer } and: { slotState.(voice, 5) == \live }
        and: { forgotten } and: { fails.isEmpty },
        "notes: noteOn on a slot whose start failed starts it, and noteOff on an empty slot is silent (started %, forgotten %, server failures %)".format(
            onServer, forgotten, fails));
    watcher.free;
    command.(\noteOff, voice, 5, 1);
    h.awaitSync; 0.1.wait;
};

// A live slot with no synth (#941: a state the record can hold, the slot's
// state and synth being two fields, that no command should leave): noteSynths
// skips it, and so do releaseNote (a noteOff, a voiceOff) and noteOn's live
// branch, each with one invariant line and nothing sent or changed, where
// both sent a message to nil and raised. The slot is set so by hand.
checkLiveWithoutSynth = {
    var voice = 1, slot = 4, record, lines = List.new, previous = engine.postInvariantWarning, raised = List.new, kept, nodes;
    startSynthVoice.(voice);
    command.(\setNotePool, 16);
    record = slotRecord.(voice, slot);
    record[\state] = \live;
    record[\synth] = nil;
    nodes = h.synthTree(engine.voiceGroup).size;
    engine.postInvariantWarning = { arg line; lines.add(line) };
    try { engine.releaseNote(voice, slot) } { arg error; raised.add(\releaseNote) };
    try { command.(\noteOn, voice, slot, 62.0, 293.66, 1.0, 1.0) } { arg error; raised.add(\noteOn) };
    h.awaitSync;
    engine.postInvariantWarning = previous;
    kept = (slotState.(voice, slot) == \live) and: { slotSynth.(voice, slot).isNil } and: { h.synthTree(engine.voiceGroup).size == nodes };
    check.(raised.isEmpty and: { kept } and: { lines.size == 2 } and: { lines.every({ arg line; line.find("no synth").notNil }) },
        "notes: releaseNote and a noteOn on a live slot with no synth do nothing and warn (#941; raised in %, slot kept %, % invariant lines)".format(
            raised.asArray, kept, lines.size));
    record[\state] = \empty;
    h.stopAllVoices;
};

// A synth voice's extra note: one voice synth of the voice's def at the
// head of voiceGroup, writing the voice's bus (which its one ring writer
// records and its one grain synth grains), at the note's own freq, started
// with its accent (t_trig 1 at its velocity) and its park open. The voice
// (3, Sub) runs on its synth source
checkSynthNote = {
    var voice = 3, own, synth, nodes, bundle, start;
    startSynthVoice.(voice);
    command.(\setNotePool, 16);
    own = engine.synths[engine.voiceKey(voice)];
    command.(\noteExpression, voice, 1, *neutralExpression);
    bundle = server.makeBundle(false, { command.(\noteOn, voice, 1, 57.0, 220.0, 1.0, 0.6) });
    server.sendBundle(nil, *bundle);
    h.awaitSync;
    synth = slotSynth.(voice, 1);
    start = bundle.detect({ arg msg; (msg[0] == 9) and: { synth.notNil } and: { msg[2] == synth.nodeID } });
    nodes = h.synthTree(engine.voiceGroup);
    check.(synth.notNil and: { slotState.(voice, 1) == \live } and: { nodes.first.notNil } and: { nodes.first[\id] == synth.nodeID }
        and: { nodes.first[\def] == engine.voiceDefFor(voice) }
        and: { nodes.first[\controls][\out] == engine.granBuses[voice].index }
        and: { near.(nodes.first[\controls][\freq], 220) } and: { near.(controlOf.(own, \freq), 110) }
        and: { near.(nodes.first[\controls][\velocity], 0.6) } and: { nodes.first[\controls][\noteGate] == 1 }
        and: { start.notNil and: { start.indexOf(\t_trig).notNil } and: { start[start.indexOf(\t_trig) + 1] == 1 } },
        "notes: a synth voice's note is one voice synth at the head of voiceGroup, on the voice's bus, with its own freq (first node %, started with t_trig %)".format(
            nodes.first !? { arg node; [node[\def], node[\controls][\out], node[\controls][\freq]] },
            start !? { start.indexOf(\t_trig) !? { arg index; start[index + 1] } }));
};

// A chord of eight on the synth voice (its own note and seven extra notes):
// eight voice synths of its def on its bus, and still one grain synth on its
// synth path, one ring writer of its bus and one mod synth reading it
checkSynthChord = {
    var voice = 3, nodes, voiceSynths, grains, writers, mods;
    (2 .. 7).do({ arg slot; playNote.(voice, slot, 1.0, 1.0, 110.0 * (1 + (slot / 4))) });
    h.awaitSync;
    nodes = h.synthTree(h.context.xg);
    voiceSynths = nodes.count({ arg node; (node[\def] == engine.voiceDefFor(voice)) and: { node[\controls][\out] == engine.granBuses[voice].index } });
    grains = nodes.count({ arg node; h.grainDefs.includes(node[\def]) and: { node[\controls][\out] == engine.voicePathBus(voice, 0).index } });
    writers = nodes.count({ arg node; node[\def].asString.beginsWith("strataRingWrite") and: { node[\controls][\in] == engine.granBuses[voice].index } });
    mods = nodes.count({ arg node; (node[\def] == \strataMod) and: { node[\controls][\in] == engine.granBuses[voice].index } });
    check.((voiceSynths == 8) and: { grains == 1 } and: { writers == 1 } and: { mods == 1 } and: { notesOf.(voice).size == 7 },
        "notes: the voice's grain synth, ring writer and mod synth stay one each under a chord of eight (% voice synths, % grain synths, % ring writers, % mod synths)".format(
            voiceSynths, grains, writers, mods));
};

// setVoiceParam on the chord's voice: a synthesis param (drift), the voice's
// release time and amp reach every note's voice synth; freq only the own
// note's
checkVoiceFanOut = {
    var voice = 3, own = engine.synths[engine.voiceKey(voice)], notes = notesOf.(voice), all, freqs;
    command.(\setVoiceParam, voice, \drift, 0.05);
    command.(\setVoiceParam, voice, \releaseTime, 1.5);
    command.(\setVoiceParam, voice, \amp, 0.3);
    command.(\setVoiceParam, voice, \freq, 55.0);
    h.awaitSync;
    all = [own] ++ notes;
    freqs = notes.collect({ arg synth; controlOf.(synth, \freq) });
    check.((notes.size == 7) and: { all.every({ arg synth; near.(controlOf.(synth, \drift), 0.05) and: { near.(controlOf.(synth, \releaseTime), 1.5) }
            and: { near.(controlOf.(synth, \amp), 0.3) } }) }
        and: { near.(controlOf.(own, \freq), 55) } and: { freqs.every({ arg freq; freq.notNil and: { freq > 100 } }) },
        "notes: setVoiceParam reaches every note's synth, and freq only the own note's (own freq %, the notes' %)".format(
            controlOf.(own, \freq), freqs));
    command.(\setVoiceParam, voice, \drift, 0.02);
    command.(\setVoiceParam, voice, \releaseTime, 12.0);
    command.(\setVoiceParam, voice, \amp, 0.2);
    command.(\setVoiceParam, voice, \freq, 110.0);
};

// A note's expression by its kind: a voice synth note takes bend, amp and
// main (noteMain), a grain note bend, amp, position and size (notePos,
// noteSize). The buffer voice (1) plays a note in slot 1
checkExpressionKinds = {
    var synthVoice = 3, bufferVoice = 1, voiceNote = slotSynth.(synthVoice, 1), grainNote, voiceValues, grainValues;
    startBufferVoice.(bufferVoice);
    playNote.(bufferVoice, 1, 1.0);
    h.awaitSync;
    grainNote = slotSynth.(bufferVoice, 1);
    command.(\noteExpression, synthVoice, 1, 1.5, 0.8, 0.3, -0.3, 0.6);
    command.(\noteExpression, bufferVoice, 1, 0.75, 1.2, 0.4, -0.4, 0.9);
    h.awaitSync;
    voiceValues = [\noteBend, \noteAmp, \noteMain].collect({ arg name; controlOf.(voiceNote, name) });
    grainValues = [\noteBend, \noteAmp, \notePos, \noteSize].collect({ arg name; controlOf.(grainNote, name) });
    check.(voiceNote.notNil and: { grainNote.notNil }
        and: { [voiceValues, [1.5, 0.8, 0.6]].flop.every({ arg pair; near.(pair[0], pair[1]) }) }
        and: { [grainValues, [0.75, 1.2, 0.4, -0.4]].flop.every({ arg pair; near.(pair[0], pair[1]) }) },
        "notes: main reaches a voice-synth note's noteMain and position and size a grain note's (voice synth note: %; grain note: %)".format(
            voiceValues, grainValues));
    (1 .. 7).do({ arg slot; command.(\noteOff, synthVoice, slot, 1); command.(\noteExpression, synthVoice, slot, *neutralExpression) });
    command.(\noteOff, bufferVoice, 1, 1);
    command.(\noteExpression, bufferVoice, 1, *neutralExpression);
    h.awaitSync; 0.1.wait;
};

// The own note's park (slot 0), on a synth voice (4, Pulse: once its 2 s
// attack is over, its attack and release set short, since the park takes the
// voice's times), a buffer voice
// (1) and an input voice (2, fed a test tone): noteOff on slot 0 sets
// noteGate 0 on the synth that sounds the own note (the voice synth, or the
// grain synth), whose level falls to 0 over its release while every synth
// stays; noteOn on slot 0 sets it to 1 and the level comes back (no node
// either way)
checkPark = {
    var tone = Synth(\strataCheckTone, [\out, engine.inputBus], engine.voiceGroup, \addToHead), results;
    startSynthVoice.(4);
    startBufferVoice.(1);
    startInputVoice.(2);
    h.awaitSync; 2.3.wait;
    command.(\setVoiceParam, 4, \attackTime, 0.05);
    command.(\setVoiceParam, 4, \releaseTime, 0.3);
    results = [[4, engine.voiceKey(4), 0.6], [1, engine.grainKey(1), 2.4], [2, engine.grainKey(2), 2.4]].collect({ arg each;
        var voice = each[0], synth = engine.synths[each[1]], probe = levelProbe.(voice), before, parked, back, nodes, gate, kept;
        h.awaitSync;
        before = h.measure(probe[0], probe[1], 0.3)[0];
        nodes = h.synthNames(h.context.xg).size;
        command.(\noteOff, voice, 0, 0);
        h.awaitSync;
        gate = controlOf.(synth, \noteGate);
        each[2].wait;
        parked = h.measure(probe[0], probe[1], 0.2)[0];
        kept = (engine.synths[each[1]] === synth) and: { synth.isPlaying } and: { h.synthNames(h.context.xg).size == nodes };
        command.(\noteOn, voice, 0, 60.0, 220.0, 1.0, 1.0);
        h.awaitSync; 0.4.wait;
        back = h.measure(probe[0], probe[1], 0.3)[0];
        probe[0].free; probe[1].free;
        [voice, gate, before, parked, back, kept, controlOf.(synth, \noteGate)]
    });
    tone.free;
    check.(results.every({ arg each; (each[1] == 0) and: { each[2] > 0.01 } and: { each[3] < (each[2] * 0.01) }
            and: { each[4] > (each[2] * 0.5) } and: { each[5] } and: { each[6] == 1 } }),
        "notes: noteOff on slot 0 parks the own note: its synths stay, its level falls to 0; noteOn on slot 0 brings it back (per voice [voice, noteGate parked, level before, parked, back, synths kept, noteGate after]: %)".format(
            results.collect({ arg each; [each[0], each[1], each[2].round(0.001), each[3].round(0.0001), each[4].round(0.001), each[5], each[6]] })));
    command.(\setVoiceParam, 4, \attackTime, 2.0);
    command.(\setVoiceParam, 4, \releaseTime, 4.0);
    h.stopAllVoices;
};

// voiceOff releases every extra note with the voice (their gate 0, their
// slots releasing); voiceOn after it re-gates only the own synths (no new
// node) and leaves the extra tails to end; after the longest release (the
// grain synths' 2 s, Karplus's 2 s) every slot is empty. A buffer voice (1)
// and a synth voice (5) hold three extra notes each; voiceOn also unparks
// the own note and puts its expression back to neutral
checkVoiceCommands = {
    var voices = [1, 5], notes, own, nodes, released, regated, tails, parkReset;
    command.(\setNotePool, 8);
    startBufferVoice.(1);
    startSynthVoice.(5);
    voices.do({ arg voice; (1 .. 3).do({ arg slot; playNote.(voice, slot, 1.0 + (slot / 4), 1.0, 220.0 * (1 + (slot / 4))) }) });
    command.(\noteOff, 1, 0, 0);
    command.(\noteExpression, 1, 0, 2.0, 0.5, 0.5, 0.5, 0.5);
    h.awaitSync;
    notes = voices.collect({ arg voice; notesOf.(voice) });
    own = voices.collect({ arg voice; h.voiceSynths(voice) });
    voices.do({ arg voice; command.(\voiceOff, voice) });
    h.awaitSync;
    released = voices.every({ arg voice, index; (1 .. 3).every({ arg slot; slotState.(voice, slot) == \releasing })
        and: { notes[index].every({ arg synth; controlOf.(synth, \gate) == 0 }) } });
    nodes = h.synthNames(h.context.xg).size;
    voices.do({ arg voice; command.(\voiceOn, voice, 110.0, 0.2, 0.0, 0.1, 20.0, 1.0) });
    h.awaitSync;
    regated = (h.synthNames(h.context.xg).size == nodes)
        and: { voices.every({ arg voice, index; h.voiceSynths(voice).every({ arg synth, key; synth === own[index][key] }) }) }
        and: { voices.every({ arg voice, index; (1 .. 3).every({ arg slot; slotState.(voice, slot) == \releasing })
            and: { notes[index].every({ arg synth; controlOf.(synth, \gate) == 0 }) } }) };
    parkReset = (slotRecord.(1, 0)[\parked] == false) and: { slotRecord.(1, 0)[\expression][\bend] == 1 }
        and: { controlOf.(ownGrain.(1), \noteGate) == 1 } and: { near.(controlOf.(ownGrain.(1), \noteBend), 1) };
    check.(released and: { regated } and: { parkReset },
        "notes: voiceOff releases every note and voiceOn after it re-gates only the own synths (released %, re-gated only the own %, own note unparked and neutral %)".format(
            released, regated, parkReset));
    tails = h.waitFor({ voices.every({ arg voice; (1 .. 7).every({ arg slot; slotState.(voice, slot) == \empty }) }) }, 3);
    check.(tails and: { notes.flatten.every({ arg synth; synth.isPlaying.not }) },
        "notes: after voiceOff and the longest release every slot is empty (% slots left)".format(
            voices.collect({ arg voice; (1 .. 7).reject({ arg slot; slotState.(voice, slot) == \empty }) })));
    h.stopAllVoices;
};

// A full pool (4) on the buffer voice (1): two live notes and two releasing
// (the older first); a new note cuts the oldest releasing one (its slot
// empty, its synth cutting) and leaves the other releasing. With the pool
// full of live notes a new note is refused with one line, starting nothing
checkPoolFull = {
    var voice = 1, before, lines = List.new, cut;
    startBufferVoice.(voice);
    command.(\setNotePool, 4);
    (1 .. 4).do({ arg slot; playNote.(voice, slot, 1.0) });
    h.awaitSync;
    command.(\noteOff, voice, 2, 0);
    command.(\noteOff, voice, 3, 0);
    cut = slotSynth.(voice, 2);
    playNote.(voice, 5, 1.5);
    h.awaitSync;
    check.((slotState.(voice, 2) == \empty) and: { slotCutting.(voice, 2) === cut } and: { slotState.(voice, 3) == \releasing }
        and: { slotState.(voice, 5) == \live } and: { heldCount.value == 4 },
        "notes: with the pool full of live and releasing notes a new note cuts the oldest releasing one (slots 1-5: %, % held)".format(
            (1 .. 5).collect({ arg slot; slotState.(voice, slot) }), heldCount.value));
    playNote.(voice, 3, 1.0);   // slot 3 was releasing: its tail is cut, a new note starts
    h.awaitSync; 0.1.wait; h.awaitSync;   // past the kill fade
    before = h.synthNames(h.context.xg).size;
    withIgnoredLines.(lines, { playNote.(voice, 6, 1.0) });
    h.awaitSync;
    check.((lines.size == 1) and: { lines.first.beginsWith("strata: noteOn ignored: ") } and: { slotState.(voice, 6) == \empty }
        and: { h.synthNames(h.context.xg).size == before } and: { heldCount.value == 4 },
        "notes: with the pool full of live notes a new note is refused with one line (%; % held)".format(lines.asArray, heldCount.value));
    h.stopAllVoices;
};

// A random run of 2000 commands over the seven voices (three synth voices,
// two buffer voices, two input voices, all running): noteOn, noteOff (a
// release or a cut) on random extra slots, now and then a voiceOff and
// voiceOn, a new pool size, a source switch (the synth, two slots, the input
// or a voice source), a freeze or an unfreeze, or a type switch. After every
// command live and releasing extra notes are within the pool, and cutting
// note synths within it too, and every extra slot of every voice is as
// docs/notes/engine/notes.md has it (The cuts and restarts): a state exactly
// while it has a synth (a live or releasing slot has one, an empty slot
// none), and a synth new since the command before of the kind the voice was
// at its start, by the voice's source and freeze (a slot's \buffer; the
// input's or a voice source's \input; a frozen synth voice's \stream; any
// other synth voice's \voice), of that kind's def (\strataGrainBuf,
// \strataGrainRing, the voice's type's def). The source, the freeze and the
// type are the run's own record of its commands (every voice unfrozen at the
// start; a freeze sets it, a switch to another source ends it, as every
// voice runs throughout), never read from the engine. The run must start notes of
// all four kinds and restart some (a new synth in a slot whose last one the
// same command cut). At the end the note synths the server runs (one
// /g_queryTree) are exactly those the slots hold, none held twice
// (h.noteNodesAgree)
checkPoolRandom = {
    var random = Pseed(7, Pwhite(0.0, 1.0)).asStream, held = 0, cutting = 0, over = List.new, pool = 8, agree;
    var sources = [0, 1, 2, engine.inputSource, 0, engine.inputSource, 0];
    var switchSources = [0, 1, 2, engine.inputSource] ++ (0 .. (engine.numVoices - 1)).collect({ arg each; engine.voiceSourceFirst + each });
    var pick = { arg items; items[(random.next * items.size).floor.asInteger.min(items.size - 1)] };
    var lastSynths = Array.fill(engine.numVoices, { Array.newClear(engine.noteSlots) }), slotFailure, slotFailures = 0;
    var kinds = IdentityDictionary.new, restarts = 0, kindNow, defOf, checkSlots;
    var types = (0 .. (engine.numVoices - 1)).collect({ arg voice; engine.voiceType(voice) });
    // the run's record of its commands: each voice's source, freeze and type
    var sourceOf = sources.copy, frozenOf = Array.fill(engine.numVoices, false), typeOf = types.copy, follow;
    follow = { arg message;
        var voice = message[1];
        switch (message[0])
        { \setGrainSource } { if (message[2] != sourceOf[voice]) { frozenOf[voice] = false }; sourceOf[voice] = message[2] }
        { \setGrainParam } { if (message[2] == \freeze) { frozenOf[voice] = message[3] > 0 } }
        { \setVoiceType } { typeOf[voice] = message[2] };
    };
    // the kind a voice's note starts as, by the run's record of its source and freeze
    kindNow = { arg voice;
        var source = sourceOf[voice];
        case
        { [1, 2].includes(source) } { \buffer }
        { source != 0 } { \input }
        { frozenOf[voice] } { \stream }
        { \voice }
    };
    defOf = { arg kind, voice; switch (kind, \voice, { engine.voiceTypeDefs[typeOf[voice]] }, \buffer, { \strataGrainBuf }, { \strataGrainRing }) };
    // every extra slot after a command: the first problem kept
    checkSlots = { arg index, message;
        engine.numVoices.do({ arg voice;
            var records = state[\slots][voice], kind;
            (1 .. (engine.noteSlots - 1)).do({ arg slot;
                var record = records[slot], synth = record[\synth], problem;
                if ([\empty, \live, \releasing].includes(record[\state]).not or: { (record[\state] == \empty) != synth.isNil }) {
                    problem = "state % with synth %".format(record[\state], synth !? _.nodeID);
                };
                if (problem.isNil and: { synth.notNil } and: { synth !== lastSynths[voice][slot] }) {
                    kind = kind ?? { kindNow.(voice) };
                    if ((record[\kind] != kind) or: { synth.defName.asSymbol != defOf.(kind, voice) }) {
                        problem = "a new % note of % (the voice's %, its def %)".format(record[\kind], synth.defName, kind, defOf.(kind, voice));
                    } {
                        kinds[kind] = (kinds[kind] ? 0) + 1;
                        if (lastSynths[voice][slot].notNil and: { record[\cutting] === lastSynths[voice][slot] }) { restarts = restarts + 1 };
                    };
                };
                if (problem.notNil) {
                    slotFailures = slotFailures + 1;
                    slotFailure = slotFailure ?? { [index, message, voice, slot, problem] };
                };
                lastSynths[voice][slot] = synth;
            });
        });
    };
    [0, 1].do({ arg slot;
        if (engine.bufferFrames[slot] == 0) { command.(\loadBuffer, slot, h.stereoPath, 0); h.waitFor({ engine.bufferFrames[slot] > 0 }, 3) };
    });
    sources.do({ arg source, voice;
        command.(\setGrainParam, voice, \freeze, 0.0);
        command.(\setGrainSource, voice, source);
        command.(\voiceOn, voice, 110.0, 0.2, 0.0, 0.1, 10.0, 1.0);
    });
    command.(\setNotePool, pool);
    h.awaitSync;
    withIgnoredLines.(List.new, {
        2000.do({ arg index;
            var draw = random.next, voice = (random.next * 7).floor.asInteger.min(6), slot = (random.next * 7).floor.asInteger.min(6) + 1;
            var send = { arg ... message; follow.(message); command.(*message); checkSlots.(index, message) };
            case
            { draw < 0.45 } { playNote.(voice, slot, 0.5 + random.next, 1.0, 110.0 + (random.next * 400)); checkSlots.(index, [\noteOn, voice, slot]) }
            { draw < 0.65 } { send.(\noteOff, voice, slot, 0) }
            { draw < 0.78 } { send.(\noteOff, voice, slot, 1) }
            { draw < 0.83 } { send.(\voiceOff, voice); send.(\voiceOn, voice, 110.0, 0.2, 0.0, 0.1, 10.0, 1.0) }
            { draw < 0.88 } { send.(\setGrainSource, voice, pick.(switchSources)) }
            { draw < 0.93 } { send.(\setGrainParam, voice, \freeze, pick.([0.0, 1.0])) }
            { draw < 0.97 } { send.(\setVoiceType, voice, pick.((0 .. (engine.numVoiceTypes - 1)))) }
            { pool = (random.next * 17).floor.asInteger.min(16); send.(\setNotePool, pool) };
            held = max(held, heldCount.value);
            cutting = max(cutting, cuttingCount.value);
            if ((heldCount.value > pool) or: { cuttingCount.value > pool }) { over.add([index, heldCount.value, cuttingCount.value, pool]) };
            if ((index % 25) == 24) { h.awaitSync; 0.01.wait };
        });
    });
    h.awaitSync;
    agree = h.noteNodesAgree;
    check.(over.isEmpty and: { held > 0 } and: { agree[0] },
        "notes: live and releasing extra notes never exceed the pool (2000 commands over seven voices: at most % held and % cutting; over the pool at %; at the end the server's note synths the slots' %, % on the server, % in the slots, held twice %)".format(
            held, cutting, over.keep(5), agree[0], agree[1].size, agree[2].size, agree[3]));
    check.(slotFailure.isNil and: { [\voice, \buffer, \input, \stream].every({ arg kind; (kinds[kind] ? 0) > 0 }) } and: { restarts > 0 },
        "notes: in that run every extra slot has a state exactly while it has a synth, and each new synth the kind its voice was at its start (the first of % problems: %; new notes by kind %, % restarted)".format(
            slotFailures, slotFailure, kinds.asSortedArray, restarts));
    h.stopAllVoices;
    engine.numVoices.do({ arg voice;
        command.(\setGrainParam, voice, \freeze, 0.0);
        command.(\setVoiceType, voice, types[voice]);
    });
    h.awaitSync;
};

// setNotePool below what is held cuts the notes past it: the oldest
// releasing first, then the oldest live. Six notes on the buffer voice
// (slots 1-6, in that order), slot 6 then released: a pool of 4 cuts slot 6
// (releasing) and slot 1 (the oldest live)
checkPoolShrink = {
    var voice = 1;
    startBufferVoice.(voice);
    command.(\setNotePool, 8);
    (1 .. 6).do({ arg slot; playNote.(voice, slot, 1.0) });
    command.(\noteOff, voice, 6, 0);
    command.(\setNotePool, 4);
    h.awaitSync;
    check.(([\empty, \live, \live, \live, \live, \empty] == (1 .. 6).collect({ arg slot; slotState.(voice, slot) }))
        and: { slotCutting.(voice, 1).notNil } and: { slotCutting.(voice, 6).notNil } and: { heldCount.value == 4 },
        "notes: setNotePool below what is held cuts the oldest notes past it (slots 1-6: %)".format(
            (1 .. 6).collect({ arg slot; slotState.(voice, slot) })));
    h.stopAllVoices;
};

// With a pool of 2, notes started and cut on every extra slot of the buffer
// voice in turn, the commands sent without a yield (no /n_end is handled
// meanwhile, so no kill fade ends on its own for sclang): after each command
// at most two cutting note synths, the oldest freed at once; on the server,
// with a live note started on slot 1 after each round, exactly two in their
// kill fade (kill 1) beside one live (gate 1, kill 0): the bound reached.
// Each round and its read run with the voice's mix group paused (/n_run 0,
// the check's own message): the engine's starts, cuts and frees reach the
// server as sent, but no kill fade advances, so the read sees every cutting
// synth the engine left however long the sync and the query take. Unpaused,
// a read that came more than 50 ms after the last cut found them ended
// (#714). The group runs again before the next round's cut.
checkCuttingBound = {
    var voice = 1, worst = 0, worstServer = 0, own, rounds = List.new, group;
    startBufferVoice.(voice);
    command.(\setNotePool, 2);
    own = ownGrain.(voice);
    group = engine.voiceMixGroup(voice);
    3.do({
        server.sendMsg('/n_run', group.nodeID, 0);
        (1 .. 7).do({ arg slot;
            playNote.(voice, slot, 1.0);
            worst = max(worst, cuttingCount.value);
            command.(\noteOff, voice, slot, 1);
            worst = max(worst, cuttingCount.value);
        });
        playNote.(voice, 1, 1.0);
        h.awaitSync;
        rounds.add(h.synthTree(engine.voiceMixGroup(voice)).select({ arg node; (node[\def] == \strataGrainBuf) and: { node[\id] != own.nodeID } })
            .inject([0, 0], { arg counts, node;
                [counts[0] + ((node[\controls][\kill] > 0).binaryValue),
                    counts[1] + (((node[\controls][\gate] > 0) and: { node[\controls][\kill] == 0 }).binaryValue)] }));
        worstServer = max(worstServer, rounds.last[0]);
        server.sendMsg('/n_run', group.nodeID, 1);
        command.(\noteOff, voice, 1, 1);
        0.1.wait;
    });
    check.((worst == 2) and: { rounds.every({ arg counts; counts == [2, 1] }) },
        "notes: cutting note synths never exceed the pool (a pool of 2: at most % cutting tracked; on the server after each round [cutting, live]: %)".format(
            worst, rounds.asArray));
    h.stopAllVoices;
};

// A source switch of a running voice under a chord (voice 6, Ring): three
// live extra notes (slots 1-3) and one releasing (slot 4). Synth -> buffer
// (slot 1) -> input -> synth: each switch cuts every extra note and
// restarts each live one on the new source from its kept values, in the
// switch's bundle (a kill 1 to each old note's synth, an /s_new of each
// new one and of the voice's new own grain synth, all in one bundle of what
// reached the server's NetAddr: h.wireUnits); the releasing one is cut
// and not restarted. The live count is the same before and after, each live
// slot holds its new synth (of the new source's kind) and the old one only
// as its cutting synth
checkSourceSwitch = {
    var voice = 6, results = List.new, kindOf = IdentityDictionary[0 -> \voice, 1 -> \buffer], defOf;
    kindOf[engine.inputSource] = \input;
    defOf = (voice: engine.voiceDefFor(voice), buffer: \strataGrainBuf, input: \strataGrainRing);
    startSynthVoice.(voice);
    command.(\setNotePool, 16);
    if (engine.bufferFrames[0] == 0) { command.(\loadBuffer, 0, h.stereoPath, 0); h.waitFor({ engine.bufferFrames[0] > 0 }, 3) };
    (1 .. 4).do({ arg slot; playNote.(voice, slot, 1.0 + (slot / 8), 1.0, 220.0 + (slot * 55)) });
    command.(\noteOff, voice, 4, 0);
    h.awaitSync;
    [1, engine.inputSource, 0].do({ arg source;
        var old = (1 .. 4).collect({ arg slot; slotSynth.(voice, slot) }), live = (1 .. 4).select({ arg slot; slotState.(voice, slot) == \live });
        // (the cutting entries read before any yield: a kill fade ends 50 ms on)
        var units = h.wireUnits({ command.(\setGrainSource, voice, source) }), bundle, new, nodes, ok, ownGrainSynth;
        var cutting = (1 .. 4).collect({ arg slot; slotCutting.(voice, slot) });
        new = (1 .. 4).collect({ arg slot; slotSynth.(voice, slot) });
        ownGrainSynth = ownGrain.(voice);
        // the one sent bundle that holds every restarted note's start, the own
        // grain synth's start and every old note's kill (nil if they were split)
        bundle = units.detect({ arg unit;
            ([ownGrainSynth] ++ live.collect({ arg slot; new[slot - 1] })).every({ arg synth;
                synth.notNil and: { unit.any({ arg msg; (msg[0] == 9) and: { msg[2] == synth.nodeID } }) } })
                and: { old.reject(_.isNil).every({ arg synth; sentValue.(unit, synth, \kill) == 1 }) }
        }) ? [];
        h.awaitSync;
        nodes = h.synthTree(h.context.xg);
        ok = ((1 .. 4).select({ arg slot; slotState.(voice, slot) == \live }) == live) and: { slotState.(voice, 4) == \empty }
            and: { live.every({ arg slot; var synth = new[slot - 1];
                synth.notNil and: { synth !== old[slot - 1] } and: { cutting[slot - 1] === old[slot - 1] }
                    and: { slotRecord.(voice, slot)[\kind] == kindOf[source] }
                    and: { nodes.detect({ arg node; node[\id] == synth.nodeID }) !? { arg node; node[\def] == defOf[kindOf[source]] } ? false }
                    and: { bundle.any({ arg msg; (msg[0] == 9) and: { msg[2] == synth.nodeID } }) } }) }
            and: { old.reject(_.isNil).every({ arg synth; sentValue.(bundle, synth, \kill) == 1 }) };
        results.add([source, ok and: { bundle.notEmpty }, live, units.size]);
    });
    check.(results.every({ arg each; each[1] }) and: { results.every({ arg each; each[2] == [1, 2, 3] }) }
        and: { (1 .. 3).every({ arg slot; near.(controlOf.(slotSynth.(voice, slot), \freq), 220.0 + (slot * 55)) }) },
        "notes: a source switch under a chord cuts every extra note and restarts the held ones on the new source in one bundle ([source, ok, live slots, bundles and messages sent]: %)".format(
            results.asArray));
    h.stopAllVoices;
};

// A buffer load into the slot a buffer voice reads, under its notes (two
// live, one releasing): the load's first step (in the command's bundle)
// sends every grain synth reading the slot bufFrames 0 (the fade), the
// notes' included; once the
// file is in, the voice's live grain synths, its live notes' included, take
// the slot's new length and rate, and the releasing note keeps bufFrames 0
checkBufferLoad = {
    var voice = 1, notes, tail, own, faded, loaded, bundle;
    startBufferVoice.(voice);
    command.(\setNotePool, 8);
    (1 .. 3).do({ arg slot; playNote.(voice, slot, 1.0) });
    command.(\noteOff, voice, 3, 0);
    h.awaitSync;
    own = ownGrain.(voice);
    notes = [slotSynth.(voice, 1), slotSynth.(voice, 2)];
    tail = slotSynth.(voice, 3);
    // (the load's first step, the fade, is in the command's own bundle:
    // read there, since the rest follows within bufferFadeWait)
    bundle = server.makeBundle(false, { command.(\loadBuffer, 0, h.monoPath, 0) });
    server.sendBundle(nil, *bundle);
    faded = ([own, tail] ++ notes).collect({ arg synth; sentValue.(bundle, synth, \bufFrames) });
    h.waitFor({ engine.bufferFrames[0] == 4410 }, 3);
    h.awaitSync; 0.05.wait;
    loaded = ([own] ++ notes).collect({ arg synth; [controlOf.(synth, \bufFrames), controlOf.(synth, \bufRateScale)] });
    check.(faded.every(_ == 0) and: { loaded.every({ arg pair; (pair[0] == 4410) and: { near.(pair[1], engine.bufferRateScale(0)) } }) }
        and: { controlOf.(tail, \bufFrames) == 0 },
        "notes: a buffer load fades every note reading the slot (bufFrames at the load: %; once in, the own and live notes' [bufFrames, bufRateScale]: %; the releasing note's %)".format(
            faded, loaded, controlOf.(tail, \bufFrames)));
    h.stopAllVoices;
    command.(\clearBuffer, 0);
    h.awaitSync;
};

// An input freeze (hold) under notes (voice 2, two live notes): once the copy
// is in, the own grain synth and every live note read the voice's copy ring
// at history 0 and count among its readers, and a note started while frozen
// reads it too; the freeze control reaches them all; the unfreeze sets them
// all back to the input ring, with freeze 0
checkInputFreeze = {
    var voice = 2, copy = engine.copyRingFor(voice), input = engine.ringBuffersFor(voice, engine.inputSource);
    var readers = engine.areaState[\freeze][\inputReaders], synths, frozen, back, reading;
    startInputVoice.(voice);
    command.(\setNotePool, 8);
    [1, 2].do({ arg slot; playNote.(voice, slot, 1.0 + (slot / 4)) });
    h.awaitSync;
    command.(\setGrainParam, voice, \freeze, 1.0);
    h.waitFor({ engine.areaState[\freeze][\copied][voice] }, 3);
    h.awaitSync;
    playNote.(voice, 3, 0.75);
    h.awaitSync;
    synths = [ownGrain.(voice)] ++ (1 .. 3).collect({ arg slot; slotSynth.(voice, slot) });
    reading = { arg synth, ring; (controlOf.(synth, \bufL) == ring[0].bufnum) and: { controlOf.(synth, \phaseBus) == ring[2].index } };
    frozen = synths.collect({ arg synth; synth.notNil and: { reading.(synth, copy) } and: { controlOf.(synth, \history) == 0 }
        and: { controlOf.(synth, \freeze) == 1 } and: { readers[synth].notNil } });
    command.(\setGrainParam, voice, \freeze, 0.0);
    h.awaitSync;
    back = synths.collect({ arg synth; synth.notNil and: { reading.(synth, input) } and: { controlOf.(synth, \freeze) == 0 } });
    check.(frozen.every(_ == true) and: { back.every(_ == true) },
        "notes: an input freeze points every note of the voice at the copy ring (own, notes 1-3 on the copy: %; back on the input ring after the unfreeze: %)".format(
            frozen, back));
    h.stopAllVoices;
};

// A frozen synth voice (3, Sub, frozen on hold) plays its notes as streams
// of its frozen ring: an extra note is a \strataGrainRing of the voice's own
// ring at the head of processGroup, writing its synth path (rateLevel and
// pan 0, the freeze on), at noteRate the note's rate. Slot 0's noteOn sets
// the own grain synth's noteRate and fires its accent; its noteOff parks the
// own grain synth, the synth that sounds a frozen voice's own note. The
// unfreeze, in its one bundle (as it reached the server: h.wireUnits):
// every ring-stream note cut, each live one
// restarted as a voice synth at its kept freq (a releasing one not), the own
// grain synth's noteRate back to 1 and its park open, and a parked own
// note's park on the voice synth again
checkFrozenNotes = {
    var voice = 3, ring = engine.ringBuffersFor(voice, 0), grainRingName = "\\strataGrainRing";
    var own, ownVoice, note, nodes, bundle, streams, restarted, parkedOn, ok, units;
    startSynthVoice.(voice);
    command.(\setNotePool, 8);
    h.awaitSync; 0.2.wait;
    command.(\setGrainParam, voice, \freeze, 1.0);
    h.awaitSync;
    own = ownGrain.(voice);
    ownVoice = engine.synths[engine.voiceKey(voice)];
    playNote.(voice, 1, 1.5, 1.0, 330.0);
    h.awaitSync;
    note = slotSynth.(voice, 1);
    nodes = h.synthTree(engine.processGroup);
    check.(note.notNil and: { slotRecord.(voice, 1)[\kind] == \stream } and: { nodes.first.notNil } and: { nodes.first[\id] == note.nodeID }
        and: { nodes.first[\def] == \strataGrainRing } and: { near.(nodes.first[\controls][\noteRate], 1.5) }
        and: { nodes.first[\controls][\bufL] == ring[0].bufnum } and: { nodes.first[\controls][\phaseBus] == ring[2].index }
        and: { nodes.first[\controls][\out] == engine.voicePathBus(voice, 0).index } and: { nodes.first[\controls][\rateLevel] == 0 }
        and: { nodes.first[\controls][\pan] == 0 } and: { nodes.first[\controls][\freeze] == 1 } and: { engine.ringReaders[note] == voice }
        and: { near.(controlOf.(own, \noteRate), 1) },
        "notes: on a frozen synth voice a note is a % of the voice's ring at the head of processGroup, at noteRate (first node %)".format(
            grainRingName, nodes.first !? { arg node; [node[\def], node[\controls][\noteRate], node[\controls][\bufL], node[\controls][\out]] }));

    bundle = server.makeBundle(false, { command.(\noteOn, voice, 0, 62.0, 123.0, 1.25, 0.9) });
    server.sendBundle(nil, *bundle);
    h.awaitSync;
    check.(near.(sentValue.(bundle, own, \noteRate), 1.25) and: { sentValue.(bundle, own, \t_accent) == 1 }
        and: { near.(sentValue.(bundle, own, \velocity), 0.9) } and: { near.(controlOf.(own, \noteRate), 1.25) },
        "notes: noteOn on slot 0 of a frozen synth voice sets the own grain synth's noteRate and fires its accent (sent %)".format(
            sentSets.(bundle, own)));

    command.(\noteOff, voice, 0, 0);
    h.awaitSync;
    parkedOn = [controlOf.(own, \noteGate), controlOf.(ownVoice, \noteGate)];
    check.((parkedOn == [0, 0]) and: { slotRecord.(voice, 0)[\parked] },
        "notes: slot 0 of a frozen synth voice parks on its grain synth, and its voice synth with it (ruling 44; [grain synth, voice synth] noteGate: %)".format(parkedOn));

    playNote.(voice, 2, 0.75, 1.0, 165.0);
    playNote.(voice, 3, 1.0, 1.0, 220.0);
    command.(\noteOff, voice, 3, 0);
    h.awaitSync;
    streams = (1 .. 3).collect({ arg slot; slotSynth.(voice, slot) });
    units = h.wireUnits({ command.(\setGrainParam, voice, \freeze, 0.0) });
    restarted = [1, 2].collect({ arg slot; slotSynth.(voice, slot) });
    // the one bundle of what reached the server that holds all of the
    // unfreeze (the ring writer resumed, freeze 0, the own synths' note
    // controls, the cuts, the restarts), or nothing if it was split
    bundle = units.detect({ arg unit;
        unit.any({ arg msg; (msg[0] == 12) and: { msg[1] == engine.ringWriterFor(voice).nodeID } and: { msg[2] == 1 } })
            and: { sentValue.(unit, own, \freeze) == 0 } and: { sentValue.(unit, own, \noteRate).notNil }
            and: { sentValue.(unit, ownVoice, \noteGate).notNil }
            and: { streams.every({ arg synth; sentValue.(unit, synth, \kill) == 1 }) }
            and: { restarted.every({ arg synth; synth.notNil and: { unit.any({ arg msg; (msg[0] == 9) and: { msg[2] == synth.nodeID } }) } }) }
    }) ? [];
    h.awaitSync;
    ok = streams.every({ arg synth; synth.notNil and: { sentValue.(bundle, synth, \kill) == 1 } })
        and: { restarted.every({ arg synth; synth.notNil and: { streams.includes(synth).not }
            and: { bundle.any({ arg msg; (msg[0] == 9) and: { msg[2] == synth.nodeID } and: { msg[1].asSymbol == engine.voiceDefFor(voice) } }) } }) }
        and: { [1, 2].every({ arg slot; slotRecord.(voice, slot)[\kind] == \voice }) } and: { slotState.(voice, 3) == \empty }
        and: { near.(controlOf.(restarted[0], \freq), 330) } and: { near.(controlOf.(restarted[1], \freq), 165) }
        and: { near.(sentValue.(bundle, own, \noteRate), 1) } and: { sentValue.(bundle, own, \noteGate) == 1 }
        and: { sentValue.(bundle, ownVoice, \noteGate) == 0 } and: { near.(controlOf.(own, \noteRate), 1) }
        and: { controlOf.(ownVoice, \noteGate) == 0 } and: { controlOf.(own, \freeze) == 0 } and: { bundle.notEmpty };
    check.(ok,
        "notes: an unfreeze cuts the ring-stream notes, restarts the held ones as voice synths at their freq, and returns noteRate to 1, in the unfreeze's bundle (restarted kinds %, freqs %, own grain noteRate % noteGate %, own voice synth noteGate %)".format(
            [1, 2].collect({ arg slot; slotRecord.(voice, slot)[\kind] }), restarted.collect({ arg synth; controlOf.(synth, \freq) }),
            controlOf.(own, \noteRate), controlOf.(own, \noteGate), controlOf.(ownVoice, \noteGate)));
    h.stopAllVoices;
};

// Spectral freeze (the high tier, an engine of its own): a frozen synth
// voice's spectral writer holds its ring, and a note played on it is a
// ring-stream note like a hold's; with the own note parked (on its grain
// synth) the voice's synth path still carries the note's stream of the
// frozen sound. The voice (4, Pulse) plays 2.2 s first, so its ring holds
// sound
checkSpectralNotes = {
    var root = h.tempDir +/+ "notes-high/", write = { arg path, text; File.use(path, "w", { arg file; file.write(text) }) };
    var other, to, voice = 4, note, writer, probe, bus, level, kind;
    File.mkdir(root);
    write.(root +/+ "performance.data", "performance high\nbuffer_seconds 16\n");
    write.(root +/+ "model", "Raspberry Pi 4 Model B Rev 1.4");
    write.(root +/+ "meminfo", "MemTotal:        8000000 kB\nMemFree:         6000000 kB\nMemAvailable:    7000000 kB\n");
    other = h.startEngine((settingsDir: root, modelPath: root +/+ "model", meminfoPath: root +/+ "meminfo"));
    to = { arg name ... args; h.commandTo(other, name, *args) };
    to.(\setGrainSource, voice, 0);
    to.(\voiceOn, voice, 110.0, 0.4, 0.0, 0.1, 20.0, 1.0);
    to.(\setNotePool, 8);
    h.awaitSync; 2.2.wait;
    to.(\setGrainParam, voice, \freezeMode, 1.0);
    to.(\setGrainParam, voice, \freeze, 1.0);
    h.awaitSync; 0.3.wait;
    to.(\noteExpression, voice, 1, *neutralExpression);
    to.(\noteOn, voice, 1, 67.0, 165.0, 1.5, 1.0);
    to.(\noteOff, voice, 0, 0);
    h.awaitSync;
    note = other.areaState[\notes][\slots][voice][1][\synth];
    kind = other.areaState[\notes][\slots][voice][1][\kind];
    writer = other.ringWriterFor(voice);
    2.4.wait;   // the own grain synth's park closes over the grain release
    bus = Bus.control(server, 1);
    probe = Synth(\strataCheckPeak, [\in, other.voicePathBus(voice, 0), \out, bus], other.processGroup, \addToTail);
    h.awaitSync;
    level = h.measure(probe, bus, 0.5)[0];
    probe.free; bus.free;
    check.((other.tier == \high) and: { writer.notNil } and: { writer.defName.asSymbol == \strataRingWriteSpectral }
        and: { kind == \stream } and: { note.notNil } and: { note.defName.asSymbol == \strataGrainRing }
        and: { near.(controlOf.(note, \noteRate), 1.5) } and: { level > 0.001 },
        "notes: spectral freeze plays ring-stream notes too (tier %, ring writer %, note %, kind %, the synth path's level with the own note parked %)".format(
            other.tier, writer !? { writer.defName }, note !? { note.defName }, kind, level));
    h.stopAllVoices(other);
    h.freeEngine(other);
    h.teardownSync("free high engine");
};

// Rulings 44, 48 and 49: the own note's park through a synth voice's
// freeze, read on the path the listener hears: the voice's synth path
// (voicePathBus(voice, 0), which the own grain synth writes; no extra note
// is held), with a peak meter in short windows after the unfreeze. The own
// voice synth's noteGate follows the park, frozen or not; while frozen a
// slot-0 command reaches the own grain synth too; the freeze itself parks
// nothing. The unfreeze resumes the ring writer from its paused phase, so
// for the reader's lookback (ringReadMargin + posSpread x
// ringSpreadSeconds) the grains it starts still read the ring's newest
// audio from before the freeze: the voice's ordinary ring tail, displaced
// to the unfreeze, at most that lookback plus one grain (ruling 49,
// accepted). The voice (4, Pulse: its 2 s attack waited out, then its
// attack and release 0.05 and 0.3 s) plays continuous grains of a known
// size with no size jitter. Cases:
// - during the freeze, at spread 0 and at Pulse's default 0.35, 0.1 s
//   grains: silent while frozen once the grain synth's park has fallen
//   (over grainRelease); from the bound (the lookback, plus the grain, plus
//   the margin) on silent for at least 0.5 s; the tail's peak inside it
//   under twice the voice's level playing (a doubled stream would pass it);
// - before the freeze, well before (0.6 s: past the release and the
//   lookback): the frozen stream audible (the freeze parks nothing), then
//   silent from one grain plus the margin on;
// - before the freeze, just before (0.05 s: inside the release and the
//   lookback): silent from the during cases' bound on.
// The margin, 0.1 s, covers the windows' resolution (a window's peak is
// read at its end, so a tail can land one window, about 25 ms, late), the
// unfreeze's OSC and block latency and a grain's last samples. "Silent" is
// under 1% of the level playing. The voice synth's own bus (granBuses,
// which carries only it) is read too: it holds the park, so it stays
// silent across every unfreeze (ruling 44)
checkParkThroughFreeze = {
    var voice = 4, margin = 0.1, silentFraction = 0.01, heardBus = Bus.control(server, 1), voiceBus = Bus.control(server, 1);
    var heard, voiceProbe, voiceSynth, grain, results, lookback, profile, runCase, describe, voicePlaying;
    lookback = { arg spread; engine.ringReadMargin + (spread * engine.ringSpreadSeconds) };
    // the heard path's peak in consecutive windows until `until` s after
    // `since`: [start, end, peak] each, in s after `since`
    profile = { arg since, until;
        var list = List.new(64), windowStart;
        while { (Main.elapsedTime - since) < until } {
            windowStart = Main.elapsedTime - since;
            list.add([windowStart, 0, h.measure(heard, heardBus, 0.02)[0]]);
            list.last[1] = Main.elapsedTime - since;
        };
        list.asArray
    };
    // one case: the park before (gap s before the freeze) or during it, the
    // unfreeze, and what the heard path and the voice synth's bus do; bound:
    // the time after the unfreeze from which the heard path must be silent
    runCase = { arg order, spread, size, gap, bound;
        var playing, frozen, parkedFrozen, gatesFrozen, unfrozenAt, windows, after, tail, tailEnd, voiceAfter, gatesAfter, silent;
        command.(\setGrainParam, voice, \posSpread, spread);
        command.(\setGrainParam, voice, \grainSize, size);
        h.awaitSync; 0.6.wait;   // grains of the new settings only
        playing = h.measure(heard, heardBus, 0.3)[0];
        silent = playing * silentFraction;
        if (order == \during) {
            command.(\setGrainParam, voice, \freeze, 1.0); h.awaitSync; 0.3.wait;
            frozen = h.measure(heard, heardBus, 0.3)[0];
            command.(\noteOff, voice, 0, 0); h.awaitSync;
            (engine.grainRelease + 0.4).wait;   // the own grain synth's park falls over grainRelease
            parkedFrozen = h.measure(heard, heardBus, 0.3)[0];
        } {
            command.(\noteOff, voice, 0, 0); h.awaitSync; gap.wait;
            command.(\setGrainParam, voice, \freeze, 1.0); h.awaitSync; 0.3.wait;
            frozen = h.measure(heard, heardBus, 0.3)[0];
            parkedFrozen = frozen;
            0.5.wait;   // past the voice synth's release
        };
        gatesFrozen = [controlOf.(voiceSynth, \noteGate), controlOf.(grain, \noteGate)];
        voiceProbe.set(\t_reset, 1);
        unfrozenAt = Main.elapsedTime;
        command.(\setGrainParam, voice, \freeze, 0.0);
        windows = profile.(unfrozenAt, bound + 0.6);
        voiceAfter = h.readBus(voiceBus)[0];
        gatesAfter = [controlOf.(voiceSynth, \noteGate), controlOf.(grain, \noteGate)];
        after = windows.select({ arg window; window[0] >= bound });
        tail = windows.reject({ arg window; window[0] >= bound }).inject(0, { arg most, window; max(most, window[2]) });
        tailEnd = windows.select({ arg window; window[2] >= silent }).inject(0, { arg last, window; max(last, window[1]) });
        command.(\noteOn, voice, 0, 60.0, 220.0, 1.0, 1.0);   // unparked again, for the next case
        h.awaitSync; 0.6.wait;
        (order: order, spread: spread, size: size, gap: gap, bound: bound, playing: playing, frozen: frozen,
            parkedFrozen: parkedFrozen, gatesFrozen: gatesFrozen, tail: tail, tailEnd: tailEnd, gatesAfter: gatesAfter,
            silentAfter: after.notEmpty and: { after.every({ arg window; window[2] < silent }) },
            afterSpan: if (after.isEmpty) { 0 } { after.last[1] - after.first[0] }, voiceAfter: voiceAfter, silent: silent)
    };
    describe = { arg each;
        "spread %, % s grains: playing %, frozen %, tail peak % inside the bound %, last sound % s after the unfreeze, silent after the bound for % s".format(
            each[\spread], each[\size], each[\playing].round(0.001), each[\frozen].round(0.001), each[\tail].round(0.001),
            each[\bound].round(0.001), each[\tailEnd].round(0.001), each[\afterSpan].round(0.01))
    };
    startSynthVoice.(voice);
    h.awaitSync; 2.3.wait;
    command.(\setVoiceParam, voice, \attackTime, 0.05);
    command.(\setVoiceParam, voice, \releaseTime, 0.3);
    command.(\setGrainParam, voice, \grainMode, 0.0);
    command.(\setGrainParam, voice, \sizeJitter, 0.0);
    command.(\setGrainParam, voice, \bufScan, 0.0);
    voiceSynth = engine.synths[engine.voiceKey(voice)];
    grain = ownGrain.(voice);
    heard = Synth(\strataCheckPeak, [\in, engine.voicePathBus(voice, 0), \out, heardBus], engine.processGroup, \addToTail);
    voiceProbe = Synth(\strataCheckPeak, [\in, engine.granBuses[voice], \out, voiceBus], engine.processGroup, \addToTail);
    h.awaitSync; 0.3.wait;
    voicePlaying = h.measure(voiceProbe, voiceBus, 0.3)[0];
    results = [
        [\during, 0.0, 0.1, 0, lookback.(0.0) + 0.1 + margin],
        [\during, 0.35, 0.1, 0, lookback.(0.35) + 0.1 + margin],
        [\before, 0.35, 0.1, 0.6, 0.1 + margin],
        [\before, 0.35, 0.1, 0.05, lookback.(0.35) + 0.1 + margin]
    ].collect({ arg each; runCase.(*each) });
    heard.free; voiceProbe.free;
    heardBus.free; voiceBus.free;
    results.keep(2).do({ arg each;
        check.((each[\parkedFrozen] < each[\silent]) and: { each[\silentAfter] } and: { each[\afterSpan] >= 0.5 }
            and: { each[\tail] < (2 * each[\playing]) } and: { each[\gatesFrozen] == [0, 0] } and: { each[\gatesAfter] == [0, 1] },
            "notes: on the heard path (the synth path), an unfreeze under an own note parked during the freeze leaves only the ring's tail: silent while frozen after the park (%), silent from the reader's lookback plus one grain plus 0.1 s on, the tail under twice the level playing (rulings 44, 49; %)".format(
                each[\parkedFrozen].round(0.0001), describe.(each)));
    });
    check.((results[2][\frozen] > (results[2][\playing] * 0.02)) and: { results[2][\silentAfter] } and: { results[2][\afterSpan] >= 0.5 }
        and: { results[2][\gatesFrozen] == [0, 1] } and: { results[2][\gatesAfter] == [0, 1] },
        "notes: on the heard path (the synth path), an own note parked well before the freeze leaves the frozen stream audible, and after the unfreeze silence from one grain plus 0.1 s on (ruling 44's reading: the freeze parks nothing; %)".format(
            describe.(results[2])));
    check.(results[3][\silentAfter] and: { results[3][\afterSpan] >= 0.5 } and: { results[3][\gatesAfter] == [0, 1] },
        "notes: on the heard path (the synth path), an own note parked just before the freeze (inside its release and the lookback) leaves only the ring's tail after the unfreeze, within the same bound (ruling 49; %)".format(
            describe.(results[3])));
    check.(results.every({ arg each; each[\voiceAfter] < (voicePlaying * silentFraction) }),
        "notes: on the own voice synth's bus (granBuses), the voice synth stays silent across every unfreeze under a parked own note: it holds the park (ruling 44; playing %, after each unfreeze %)".format(
            voicePlaying.round(0.001), results.collect({ arg each; each[\voiceAfter].round(0.0001) })));
    command.(\setVoiceParam, voice, \attackTime, 2.0);
    command.(\setVoiceParam, voice, \releaseTime, 4.0);
    h.stopAllVoices;
};

// Ruling 45: the held notes the engine restarts itself start silent: no
// t_accent, no t_trig, their velocity kept. A chord on a synth voice (6,
// Ring: three notes at velocity 0.7) through synth -> buffer -> input ->
// synth, then frozen with ring-stream notes and unfrozen: every /s_new of a
// restarted note that reached the server carries no accent or trigger and
// the note's velocity
checkSilentRestarts = {
    var voice = 6, starts = List.new, restartedOf, units;
    startSynthVoice.(voice);
    command.(\setNotePool, 16);
    if (engine.bufferFrames[0] == 0) { command.(\loadBuffer, 0, h.stereoPath, 0); h.waitFor({ engine.bufferFrames[0] > 0 }, 3) };
    (1 .. 3).do({ arg slot; playNote.(voice, slot, 1.0, 0.7, 220.0 + (slot * 55)) });
    h.awaitSync;
    restartedOf = { arg messages;
        (1 .. 3).collect({ arg slot; slotSynth.(voice, slot) }).collect({ arg synth;
            messages.detect({ arg msg; synth.notNil and: { msg[0] == 9 } and: { msg[2] == synth.nodeID } }) })
    };
    [1, engine.inputSource, 0].do({ arg source;
        units = h.wireUnits({ command.(\setGrainSource, voice, source) });
        starts.addAll(restartedOf.(wireMessages.(units)));
        h.awaitSync;
    });
    command.(\setGrainParam, voice, \freeze, 1.0);
    h.awaitSync;
    (1 .. 3).do({ arg slot; command.(\noteOff, voice, slot, 1) });
    (1 .. 3).do({ arg slot; playNote.(voice, slot, 1.0, 0.7, 220.0 + (slot * 55)) });
    h.awaitSync;
    units = h.wireUnits({ command.(\setGrainParam, voice, \freeze, 0.0) });
    starts.addAll(restartedOf.(wireMessages.(units)));
    h.awaitSync;
    check.((starts.size == 12) and: { starts.every(_.notNil) }
        and: { starts.every({ arg msg; ((startValue.(msg, \t_accent) ? 0) == 0) and: { (startValue.(msg, \t_trig) ? 0) == 0 }
            and: { near.(startValue.(msg, \velocity), 0.7) } }) },
        "notes: notes the engine restarts (a source switch, an unfreeze) start with no accent or trigger, their velocity kept (ruling 45; [t_accent, t_trig, velocity] of each start: %)".format(
            starts.collect({ arg msg; msg !? { [startValue.(msg, \t_accent), startValue.(msg, \t_trig), startValue.(msg, \velocity)] } })));
    h.stopAllVoices;
};

// Ruling 53 (#682): a held note the engine restarts plays its own pitch on
// the new source. A ring-stream note's rate is against the freeze
// reference (Lua's: the engine holds none), so a note that leaves the
// stream (a frozen synth voice switched to a buffer or the input, or
// unfrozen and then switched) takes its rate from its kept note, 2 ^ ((note
// - 60) / 12), at the switch (restartNotes, #1246), as Lua's note_values
// gives a buffer or input voice's note.
// The notes go as Lua sends them: each its note, its freq and the rate for
// the voice's state (on the frozen synth voice, 3, Sub at note 45, the
// reference, against 45). Each case its own line: frozen, switched to
// buffer slot 1, then the input, then back to the synth source; frozen,
// unfrozen (with no switch: voice synths at each note's freq), then
// switched to the buffer; a buffer voice's chord switched to the input,
// then to the synth source. A buffer note's scaleNote is the voice's
// reference note plus its rate's semitones (noteScaleNote)
checkRestartPitches = {
    var voice = 3, reference = 45, pitches = [52, 57, 64], slots = [1, 2, 3], results = List.new;
    var absolute = pitches.collect({ arg pitch; 2 ** ((pitch - 60) / 12) }), freqs = pitches.collect(_.midicps);
    var streams = pitches.collect({ arg pitch; 2 ** ((pitch - reference) / 12) });
    var playChord = { arg rates;
        pitches.do({ arg pitch, index; playNote.(voice, slots[index], rates[index], 1.0, freqs[index], pitch.asFloat) });
        h.awaitSync;
    };
    var read = { arg name; slots.collect({ arg slot; controlOf.(slotSynth.(voice, slot), name) }) };
    var agree = { arg values, expected, tolerance;
        (values.size == expected.size) and: { values.every({ arg value, index; near.(value, expected[index], tolerance) }) }
    };
    var switchTo = { arg source; command.(\setGrainSource, voice, source); h.awaitSync };
    var freeze = { arg value; command.(\setGrainParam, voice, \freeze, value); h.awaitSync };
    // [what, the name read, read, expected, tolerance]
    var record = { arg what, name, expected, tolerance = 0.0001; results.add([what, name, read.(name), expected, tolerance]) };
    var scaleNotes = { absolute.collect({ arg rate; engine.areaState[\scale][\notes][voice] + rate.ratiomidi }) };
    var report = { arg what;
        var result = results.detect({ arg each; each[0] == what });
        check.(agree.(result[2], result[3], result[4]),
            "notes: %: each note's % on the server % against % (ruling 53)".format(what, result[1],
                result[2].collect({ arg value; value !? { value.round(0.0001) } }), result[3].collect(_.round(0.0001))));
    };
    command.(\setNotePool, 8);
    if (engine.bufferFrames[0] == 0) { command.(\loadBuffer, 0, h.stereoPath, 0); h.waitFor({ engine.bufferFrames[0] > 0 }, 3) };
    // a frozen synth voice's chord switched to a buffer, the input, its synth
    startSynthVoice.(voice);
    freeze.(1.0);
    playChord.(streams);
    switchTo.(1);
    record.("a frozen synth voice's chord switched to a buffer", \bufRate, absolute);
    results.add(["its buffer notes' scaleNote", \scaleNote, read.(\scaleNote), scaleNotes.value, 0.001]);
    switchTo.(engine.inputSource);
    record.("then to the input", \pitchShift, absolute);
    switchTo.(0);
    record.("then to its synth source", \freq, freqs, 0.01);
    h.stopAllVoices;
    // frozen, unfrozen (no switch), then switched to the buffer
    startSynthVoice.(voice);
    freeze.(1.0);
    playChord.(streams);
    freeze.(0.0);
    record.("a frozen synth voice's chord unfrozen", \freq, freqs, 0.01);
    switchTo.(1);
    record.("then switched to a buffer", \bufRate, absolute);
    h.stopAllVoices;
    // a buffer voice's chord switched to the input, then to the synth source
    startBufferVoice.(voice);
    playChord.(absolute);
    switchTo.(engine.inputSource);
    record.("a buffer voice's chord switched to the input", \pitchShift, absolute);
    switchTo.(0);
    record.("then to the synth source", \freq, freqs, 0.01);
    h.stopAllVoices;
    // The root changes while the held notes are voice synths. A source
    // switch back to a rate-based source must use that destination's root.
    startBufferVoice.(voice);
    command.(\setGrainParam, voice, \rootNote, 48.0);
    playChord.(pitches.collect({ arg pitch; 2 ** ((pitch - 48) / 12) }));
    switchTo.(0);
    command.(\setGrainParam, voice, \rootNote, 60.0);
    switchTo.(engine.inputSource);
    record.("a keyed buffer chord switched through synth to input (#1246)", \pitchShift, absolute);
    h.stopAllVoices;
    results.do({ arg each; report.(each[0]) });
};

// Ruling 54 (#683): on a gated voice an extra note's start, a player's or a
// step's (extraNoteOn), opens the stage's step gate as retrigger does, with
// no accent: the stage gets t_gate alone (no t_trig: no accent on the
// stage), and no own synth a t_trig (no pluck, no grain trigger). An input
// voice (2, fed the check's tone, gated: 0.1 s and a 0.05 s release) read on
// its tap (the stage's whole output): closed once its gate has passed; an
// extra note's start opens it (heard 0.08 s on) and it closes again after
// the gate; a noteOn on the live note (a re-strike) opens it too. A step's
// chord (its retrigger, then a further note's noteOn at once) opens and
// closes the gate as the retrigger alone does. The engine's own restart of
// the note (a switch to a buffer under it, ruling 45) opens nothing
checkExtraNoteGate = {
    var voice = 2, saved = engine.grainControls[voice].copy, tap = engine.areaState[\record][\voiceTaps][voice];
    var peakBus = Bus.control(server, 1), tone, probe, stage, own, messages, closed, opened, after, restruck, switched, stepped;
    var heard = { arg body; probe.set(\t_reset, 1); body.value; 0.08.wait; h.awaitSync; h.readBus(peakBus)[0] };
    tone = Synth(\strataCheckTone, [\out, engine.inputBus], engine.inputSynth, \addBefore);
    if (engine.bufferFrames[0] == 0) { command.(\loadBuffer, 0, h.stereoPath, 0); h.waitFor({ engine.bufferFrames[0] > 0 }, 3) };
    command.(\setGrainParam, voice, \history, 0);
    startInputVoice.(voice);
    command.(\setNotePool, 8);
    [\seqGate, 1, \gateSeconds, 0.1, \gateRelease, 0.05].pairsDo({ arg name, value; command.(\setGrainParam, voice, name, value) });
    h.awaitSync;
    probe = Synth(\strataCheckPeak, [\in, tap, \out, peakBus], engine.processGroup, \addAfter);
    1.0.wait;
    closed = h.measure(probe, peakBus, 0.2)[0];
    stage = engine.synths[engine.voiceMixKey(voice)];
    own = ownGrain.(voice);
    opened = heard.({ messages = wireMessages.(h.wireUnits({ playNote.(voice, 1, 1.25, 0.8) })) });
    0.3.wait;
    after = h.measure(probe, peakBus, 0.2)[0];
    restruck = heard.({ command.(\noteOn, voice, 1, 64.0, 329.63, 1.26, 0.8) });
    // a step's chord, as the sequencer sends it: the retrigger, then its
    // further note's noteOn at once. The gate opens once and closes after
    // the step's gate and release as with the retrigger alone (a further
    // note's t_gate lands with the retrigger's t_trig: at most a block apart)
    0.4.wait;
    stepped = [{ command.(\retrigger, voice, 1.0) }, { command.(\retrigger, voice, 1.0); playNote.(voice, 2, 1.5, 0.8) }].collect({ arg step;
        var open = heard.(step), shut;
        0.12.wait;
        shut = h.measure(probe, peakBus, 0.15)[0];
        0.3.wait;
        [open, shut]
    });
    switched = heard.({ command.(\setGrainSource, voice, 1) });
    check.((closed < 1e-4) and: { opened > 0.01 } and: { after < 1e-4 } and: { restruck > 0.01 } and: { switched < 1e-4 }
        and: { sentCount.(messages, stage, \t_gate, 1) == 1 } and: { sentCount.(messages, stage, \t_trig, 1) == 0 }
        and: { sentCount.(messages, own, \t_trig, 1) == 0 } and: { sentCount.(messages, own, \t_accent, 1) == 0 },
        "notes: on a gated voice an extra note's start opens the step gate with no accent, and the engine's restart opens nothing (ruling 54; tap closed %, at the note %, after the gate %, at a re-strike %, at a switch %; the stage's t_gate %, t_trig %, the own grain synth's t_trig %, t_accent %)".format(
            closed.round(1e-6), opened.round(1e-4), after.round(1e-6), restruck.round(1e-4), switched.round(1e-6),
            sentCount.(messages, stage, \t_gate, 1), sentCount.(messages, stage, \t_trig, 1),
            sentCount.(messages, own, \t_trig, 1), sentCount.(messages, own, \t_accent, 1)));
    check.(stepped.every({ arg each; (each[0] > 0.01) and: { each[1] < 1e-4 } }),
        "notes: a step's retrigger with its further note's noteOn opens and closes the gate as the retrigger alone does (ruling 54; [tap at 0.08 s, 0.2-0.35 s]: retrigger alone %, with a further note %)".format(
            stepped[0].round(1e-4), stepped[1].round(1e-4)));
    [\seqGate, 0, \gateSeconds, 0.1, \gateRelease, 0.1, \voiceMute, 0].pairsDo({ arg name, value; command.(\setGrainParam, voice, name, value) });
    probe.free; tone.free; peakBus.free;
    h.stopAllVoices;
    engine.grainControls[voice] = saved;
    h.awaitSync;
};

// Ruling 47: a slot-0 noteOn on an unfrozen voice only unparks the own note
// (noteGate 1): Lua's retrigger after it accents the voice and plucks
// Karplus once. On a Karplus voice (5) a slot-0 noteOn and a retrigger send
// the own voice synth t_trig once; on a buffer voice (1) the slot-0 noteOn
// sends the own grain synth no t_accent (the stage's accent is the
// retrigger's)
checkOwnNoteOnAccent = {
    var karplus = 5, buffer = 1, voiceSynth, grain, karplusMessages, bufferMessages;
    startSynthVoice.(karplus);
    startBufferVoice.(buffer);
    voiceSynth = engine.synths[engine.voiceKey(karplus)];
    grain = ownGrain.(buffer);
    command.(\noteOff, karplus, 0, 0);
    command.(\noteOff, buffer, 0, 0);
    h.awaitSync;
    karplusMessages = wireMessages.(h.wireUnits({
        command.(\noteOn, karplus, 0, 60.0, 220.0, 1.0, 0.8);
        command.(\retrigger, karplus, 0.8);
    }));
    bufferMessages = wireMessages.(h.wireUnits({ command.(\noteOn, buffer, 0, 60.0, 220.0, 1.0, 0.8) }));
    h.awaitSync;
    check.((sentCount.(karplusMessages, voiceSynth, \t_trig, 1) == 1) and: { sentCount.(karplusMessages, voiceSynth, \noteGate, 1) == 1 }
        and: { sentCount.(bufferMessages, grain, \t_accent, 1) == 0 } and: { sentCount.(bufferMessages, grain, \noteGate, 1) == 1 },
        "notes: a slot-0 noteOn on an unfrozen voice only unparks it: with the retrigger after it Karplus gets one t_trig, and a buffer voice's grain synth no t_accent (ruling 47; Karplus t_trig sent %, buffer t_accent sent %)".format(
            sentCount.(karplusMessages, voiceSynth, \t_trig, 1), sentCount.(bufferMessages, grain, \t_accent, 1)));
    h.stopAllVoices;
};

// A failed note start frees its room in the pool (review item 7): it holds
// its room until its judgment (#1420: its timer at startConfirmWait, then
// startJudged on the server's tree) frees it and empties its slot, whatever
// slot the next note takes; makeNoteRoom forgets nothing itself. With a
// pool of 16, one start that failed (on voice 3's slot 3), judged (the
// check waits for it, awaitJudged), then sixteen notes on other slots
// (voices 1 and 2's seven, voice 3's two): all sixteen start, the server's
// note synths are the slots' (h.noteNodesAgree), and the failed one is
// forgotten
checkFailedStartRoom = {
    var failed, slots, started, agree;
    startBufferVoice.(1);
    startInputVoice.(2);
    startSynthVoice.(3);
    command.(\setNotePool, 16);
    h.awaitSync;
    failed = withheldNote.(3, 3);
    h.awaitSync;
    awaitJudged.(failed, 3, 3, "before sixteen notes fill the pool");
    slots = (1 .. 7).collect({ arg slot; [1, slot] }) ++ (1 .. 7).collect({ arg slot; [2, slot] }) ++ [[3, 1], [3, 2]];
    withIgnoredLines.(List.new, { slots.do({ arg pair; playNote.(pair[0], pair[1], 1.0) }) });
    h.awaitSync;
    started = slots.count({ arg pair; slotState.(*pair) == \live });
    agree = h.noteNodesAgree;
    check.(failed.notNil and: { started == 16 } and: { agree[0] } and: { engine.unconfirmedStarts[failed].isNil }
        and: { slotSynth.(3, 3) !== failed },
        "notes: a failed note start frees its room: after one that failed, sixteen notes all start (% of 16 started; the server's note synths the slots' %; the failed start forgotten %)".format(
            started, agree[0], engine.unconfirmedStarts[failed].isNil));
    h.stopAllVoices;
};

// A note synth freed in its kill fade (a later cut on its slot, or the
// pool's cap: freeNoteCutting, trimCuttingNotes) leaves every list it was
// in: the NodeWatcher's nodes and unconfirmedStarts, as an /n_end would
// have it (a synth that never started sends none). A pool of 2 on the
// buffer voice, five starts that never reach the server, each cut at once:
// the three the cap freed are in neither, the two still a slot's cutting
// synth are, until their judgment forgets them
checkFreedLeaveWatchers = {
    var voice = 1, watcher = NodeWatcher.newFrom(server), churned, kept, left;
    startBufferVoice.(voice);
    command.(\setNotePool, 2);
    h.awaitSync;
    churned = (1 .. 5).collect({ arg slot; var synth = withheldNote.(voice, slot); command.(\noteOff, voice, slot, 1); synth });
    h.awaitSync; 0.1.wait;
    kept = churned.select({ arg synth; (1 .. 7).any({ arg slot; slotCutting.(voice, slot) === synth }) });
    left = churned.select({ arg synth; engine.unconfirmedStarts[synth].notNil or: { watcher.nodes[synth.nodeID].notNil } });
    check.((kept.size == 2) and: { left.asSet == kept.asSet },
        "notes: a note synth freed in its kill fade leaves unconfirmedStarts and the NodeWatcher (% of 5 still listed, % still a slot's cutting synth)".format(
            left.size, kept.size));
    // the two never-started cutting synths go at their judgment (#1420,
    // #2054): out of unconfirmedStarts, never kept unjudged, and no longer
    // their slots' cutting synths (each slot taken before any wait: both
    // are judged in the first)
    kept.collect({ arg synth; [synth, (1 .. 7).detect({ arg slot; slotCutting.(voice, slot) === synth })] }).do({ arg pair;
        awaitJudged.(pair[0], voice, pair[1], "a never-started cutting synth the pool's cap left");
    });
    left = kept.select({ arg synth; (1 .. 7).any({ arg slot; slotCutting.(voice, slot) === synth }) });
    check.((kept.size == 2) and: { left.isEmpty },
        "notes: the never-started cutting synths the pool's cap left are no longer their slots' cutting synths once judged (#1420, #2054; % kept, % still cutting)".format(
            kept.size, left.size));
    h.stopAllVoices;
};

if (area.isNil or: { state.isNil }) {
    check.(false, "notes: the area runs at order 170 (no strataAreaNotes)");
} {
    checkState.value;
    checkSignatures.value;
    checkNoNodes.value;
    checkRecorded.value;
    checkIgnored.value;
    checkHookRestored.value;
    checkPool.value;
    // the note lifecycle: buffer and input notes
    checkBufferNotes.value;
    checkSlotChurn.value;
    checkInputNote.value;
    checkGrainFanOut.value;
    checkExpression.value;
    checkNoteRegion.value;
    checkFailedNoteStart.value;
    h.stopAllVoices;
    checkLiveWithoutSynth.value;
    // synth-voice notes
    checkSynthNote.value;
    checkSynthChord.value;
    checkVoiceFanOut.value;
    checkExpressionKinds.value;
    h.stopAllVoices;
    // the park, the voice's commands and the pool
    checkPark.value;
    checkVoiceCommands.value;
    checkPoolFull.value;
    checkPoolRandom.value;
    checkPoolShrink.value;
    checkCuttingBound.value;
    h.stopAllVoices;
    // sources, buffers and the input freeze
    checkSourceSwitch.value;
    checkBufferLoad.value;
    checkInputFreeze.value;
    h.stopAllVoices;
    // frozen synth voices
    checkFrozenNotes.value;
    checkSpectralNotes.value;
    h.stopAllVoices;
    // the fix round's rulings: the park through a freeze, silent restarts,
    // the slot-0 noteOn's accent
    checkParkThroughFreeze.value;
    checkSilentRestarts.value;
    checkOwnNoteOnAccent.value;
    h.stopAllVoices;
    // the final review's fixes: a restarted note's pitch (ruling 53), an
    // extra note's start opening the step gate (ruling 54)
    checkRestartPitches.value;
    checkExtraNoteGate.value;
    h.stopAllVoices;
    // 3.7's rootNote, and a held note's rate when it moves (#958)
    checkRootNote.value;
    checkHeldNoteRoot.value;
    checkStreamNoteRoot.value;
    checkNoteRange.value;
    // failed starts
    checkFailedStartRoom.value;
    checkFreedLeaveWatchers.value;
    h.stopAllVoices;
    // the pool as the area found it: none
    command.(\setNotePool, 0);
};
h.stopAllVoices;
}
