// test/engine_check/types/wave.scd
// The wave voice type's own checks (3.8, package 1f, design §3), loaded by
// the types area (test/engine_check/types.scd), a function of h: the bank
// (waveBankSize consecutive wavetables of waveTableFrames, filled on the
// server, freed by free), \strataWave's level at its defaults and at each
// own key's range ends, its energy below 8 Hz, morph's two ends, the cap
// from the pitch (#1978: what it lets the position read, nothing folded
// below the fundamental, the mute past the limit, a glide), and a held
// chord's extra notes, each a \strataWave reading the bank. Its pool size
// is the memory area's (checkVoiceSynthSizes). See docs/notes/engine/types.md
{ arg h;
var engine = h.engine, server = h.server;
var check = { arg condition, message; h.check(condition, message) };
var command = { arg name ... args; h.command(name, *args) };
var silent = engine.silentBus.index;
var bankOf = { arg target; target.areaState[\typeWave] !? { arg state; state[\bank] } };
var bank = bankOf.(engine);
var typeIndex = engine.voiceTypeDefs.indexOf(\strataWave);
var known = bank.notNil and: { typeIndex.notNil } and: { SynthDescLib.global.at(\strataWave).notNil };
// The own keys' range ends (the record's specs, lib/types/wave.lua)
var keyEnds = [[\morph, 0, 1], [\morphRate, 0.01, 1], [\morphDepth, 0, 1], [\detune, 0, 0.02]];
var levelFloor = 0.005, levelCeiling = 1, subsonicCeiling = 0.15;
// The tables' RMS within tableSpreadDb of the loudest (the controller's
// ruling at 1f's review), and morph 1's share of energy above 4.5 times
// the pitch at least morphMinimumShare above morph 0's
var tableSpreadDb = 3, morphMinimumShare = 0.25;
// How many outputs each level probe (strataCheckWaveLevel) writes
var probeChannels = 7;
// The RMS of a probe's left channel and of its highpassed left channel
// over its window of `seconds`, from its outputs
var windowRms = { arg values, seconds; [((values[4] - values[3]).max(0) / seconds).sqrt,
    ((values[6] - values[5]).max(0) / seconds).sqrt] };
// Whether value is a constant of the def (its constants map value -> index)
var defHasConstant = { arg defName, value;
    SynthDescLib.global.at(defName) !? { arg desc; desc.def.constants.keys.any({ arg each; each == value }) } ? false };
// count frames of a buffer from index, read from the server
var framesOf = { arg buffer, index, count;
    var condition = Condition(false), values;
    buffer.getn(index, count, { arg result; values = result; condition.test = true; condition.signal });
    h.awaitReply(condition);
    values ? []
};
// each bufnum's frames as the server reports them (/b_query, one /b_info)
var serverFrames = { arg bufnums;
    var condition = Condition(false), frames = IdentityDictionary.new, responder;
    responder = OSCFunc({ arg msg;
        msg.drop(1).clump(4).do({ arg info; frames[info[0]] = info[1] });
        condition.test = true; condition.signal;
    }, '/b_info', server.addr);
    server.listSendMsg(["/b_query"] ++ bufnums);
    h.awaitReply(condition);
    responder.free;
    bufnums.collect({ arg bufnum; frames[bufnum] })
};
// A \strataWave on a private bus at the given controls (the attack short,
// every crossmod slot silent)
var startWave = { arg bus, group, args;
    Synth(\strataWave, [\out, bus, \attackTime, 0.01, \modBus1, silent, \modBus2, silent, \modBus3, silent] ++ args, group)
};

// The level probe (probeChannels outputs): from t_reset, the stereo bus's
// peak, its peak below 8 Hz (two 8 Hz lowpasses), whether a bad value came,
// the integral of its left channel's square latched at `from` and at `to`
// seconds, and the same of its left channel above `high` Hz (two highpasses)
SynthDef(\strataCheckWaveLevel, { arg in, out, t_reset = 0, from = 0, to = 2, high = 990;
    var sig = In.ar(in, 2), reset = T2A.ar(t_reset), elapsed = Sweep.kr(t_reset, 1);
    var energy = A2K.kr(Integrator.ar(sig[0].squared * SampleDur.ir, 1)), low = LPF.ar(LPF.ar(sig, 8), 8);
    var highEnergy = A2K.kr(Integrator.ar(HPF.ar(HPF.ar(sig[0], high), high).squared * SampleDur.ir, 1));
    Out.kr(out, [A2K.kr(Peak.ar(sig[0].abs.max(sig[1].abs), reset)), A2K.kr(Peak.ar(low[0].abs.max(low[1].abs), reset)),
        A2K.kr(Peak.ar(CheckBadValues.ar(sig.sum, 0, 0) > 0, reset)),
        Latch.kr(energy, elapsed >= from), Latch.kr(energy, elapsed >= to),
        Latch.kr(highEnergy, elapsed >= from), Latch.kr(highEnergy, elapsed >= to)]);
}).add;
h.awaitSync;

// \strataWave holds its bank's first bufnum as a constant, and every engine
// built on this server re-adds it with its own bank: an earlier area's
// second engine (h.startEngine, freed since) has left it reading that
// engine's freed bank. On norns one engine runs at a time. Rebuild it for
// this engine
if (engine.respondsTo(\addWaveDef)) { engine.areaCall(\addWaveDef); h.awaitSync };

// "wave: the bank is eight consecutive buffers holding wavetableBankFrames":
// waveBankSize buffers of waveTableFrames, consecutive bufnums (VOsc3 reads
// a table and the next), their frames summing to 0b's wavetableBankFrames,
// each filled on the server (the 16 frames from an eighth of a table are
// not all 0), as a type after the roster's (voiceTypeDefs). (That the def
// reads its engine's bank is proven on the second engine below, whose bank
// is not at bufnum 0: the def has a 0 of its own)
{
    var bufnums = bank !? { bank.collect(_.bufnum) } ? [], sizes = bank !? { bank.collect(_.numFrames) } ? [];
    var filled = (bank ? []).collect({ arg buffer;
        framesOf.(buffer, engine.waveTableFrames div: 8, 16).any({ arg value; value.abs > 0.001 }) });
    var reported = serverFrames.(bufnums);
    check.(known and: { bank.size == engine.waveBankSize } and: { engine.waveBankSize == 8 }
        and: { (bufnums.differentiate.drop(1)).every(_ == 1) }
        and: { sizes.sum == engine.wavetableBankFrames } and: { sizes.every(_ == engine.waveTableFrames) }
        and: { reported == sizes } and: { filled.every(_ == true) }
        and: { typeIndex >= engine.numVoices },
        "wave: the bank is eight consecutive buffers holding wavetableBankFrames (bufnums %, frames %, on the server %, filled %, type %)".format(
            bufnums, sizes, reported, filled, typeIndex));
}.value;

// "wave: an engine's def reads its own bank": a second engine, whose bank
// starts past h.engine's (so not at 0, a constant the def has anyway),
// re-adds \strataWave with its own first bufnum as a constant, and not
// h.engine's (when that is not 0).
// "wave: free leaves no buffer of the bank": that bank, its bufnums taken
// first, is freed with the engine: every Buffer freed and the server
// reports no frames at any of its bufnums
{
    var target = h.startEngine, other = bankOf.(target), bufnums, before, after, freed, own, mine;
    bufnums = other !? { other.collect(_.bufnum) } ? [];
    own = bufnums.notEmpty and: { defHasConstant.(\strataWave, bufnums[0]) };
    mine = bank !? { bank[0].bufnum };
    check.(known and: { bufnums.notEmpty } and: { bufnums[0] != 0 } and: { bufnums[0] != mine } and: { own }
        and: { (mine == 0) or: { defHasConstant.(\strataWave, mine).not } },
        "wave: an engine's def reads its own bank (the second engine's first bufnum % a constant of the def %; h.engine's %)".format(
            bufnums[0], own, mine));
    before = serverFrames.(bufnums);
    h.freeEngine(target);
    h.teardownSync("free wavetable engine");
    after = serverFrames.(bufnums);
    freed = (other ? []).every({ arg buffer; buffer.bufnum.isNil });
    check.(other.notNil and: { bufnums.size == engine.waveBankSize } and: { before.every(_ == engine.waveTableFrames) }
        and: { freed } and: { after.every(_ == 0) },
        "wave: free leaves no buffer of the bank (bufnums %, frames before %, after %, Buffers freed %)".format(
            bufnums, before, after, freed));
}.value;
// (the second engine re-added the def with its own bank)
if (engine.respondsTo(\addWaveDef)) { engine.areaCall(\addWaveDef); h.awaitSync };

// "wave: at its defaults and at each own key's range ends, at 110 and
// 2000 Hz, the voice is finite, peaks above levelFloor and under 1": one
// \strataWave a case on a private bus, the others at their defaults, peaks
// over 1.5 s from 0.5 s after the start
{
    var cases = [[]] ++ keyEnds.collect({ arg entry; [[entry[0], entry[1]], [entry[0], entry[2]]] }).flatten(1);
    var results = List.new;
    [110, 2000].do({ arg freq;
        var group = Group.tail(server), buses = cases.collect({ Bus.audio(server, 2) });
        var levels = Bus.control(server, cases.size * probeChannels), probes;
        if (known) { cases.do({ arg args, index; startWave.(buses[index], group, [\freq, freq] ++ args) }) };
        probes = cases.collect({ arg args, index;
            Synth(\strataCheckWaveLevel, [\in, buses[index], \out, levels.index + (index * probeChannels)], group, \addToTail) });
        h.awaitSync; 0.5.wait;
        probes.do(_.set(\t_reset, 1));
        1.5.wait;
        h.readBus(levels).clump(probeChannels).do({ arg values, index; results.add([freq, cases[index], values[0], values[2]]) });
        group.free; h.awaitSync; buses.do(_.free); levels.free;
    });
    check.(known and: { results.size == (2 * cases.size) } and: { results.every({ arg each;
        (each[3] == 0) and: { each[2] > levelFloor } and: { each[2] < levelCeiling } }) },
        "wave: at its defaults and at each own key's range ends, at 110 and 2000 Hz, the voice is finite, peaks above % and under % ([Hz, controls, peak, bad]: %)".format(
            levelFloor, levelCeiling, results.collect({ arg each; [each[0], each[1], each[2].round(0.0001), each[3]] })));
}.value;

// "wave: in phase at the brightest table the voice peaks under 1": morph 1
// (the brightest table, whose peak is the bank's highest) with detune 0, so
// each side's three oscillators read the same phase and their peaks add,
// and morphDepth 0 (no wander away from it), at 110 and 2000 Hz at the
// default amp: the corner the cases above miss (their detune keeps the
// three apart). By arithmetic 3 x 3.89 (the table's peak) x 0.707 (the
// balance at pan 0) x 0.3 (the def's gain) x 0.3 (amp), about 0.74
{
    var group = Group.tail(server), freqs = [110, 2000], buses = freqs.collect({ Bus.audio(server, 2) });
    var levels = Bus.control(server, freqs.size * probeChannels), probes, results;
    if (known) { freqs.do({ arg freq, index;
        startWave.(buses[index], group, [\freq, freq, \morph, 1, \detune, 0, \morphDepth, 0]) }) };
    probes = freqs.collect({ arg freq, index;
        Synth(\strataCheckWaveLevel, [\in, buses[index], \out, levels.index + (index * probeChannels)], group, \addToTail) });
    h.awaitSync; 0.5.wait;
    probes.do(_.set(\t_reset, 1));
    1.5.wait;
    results = h.readBus(levels).clump(probeChannels).collect({ arg values; [values[0], values[2]] });
    check.(known and: { results.every({ arg each; (each[1] == 0) and: { each[0] > levelFloor } and: { each[0] < levelCeiling } }) },
        "wave: in phase at the brightest table (morph 1, detune 0, no wander) the voice peaks under % at 110 and 2000 Hz ([Hz, peak, bad]: %)".format(
            levelCeiling, [freqs, results].flop.collect({ arg each; [each[0], each[1][0].round(0.0001), each[1][1]] })));
    group.free; h.awaitSync; buses.do(_.free); levels.free;
}.value;

// "wave: below 8 Hz the voice peaks under subsonicCeiling of its peak":
// at its defaults at 110 Hz, over 4 s from 2 s after the start (a wavetable
// of sines has no energy at 0 Hz, and the detune's beating none either)
{
    var group = Group.tail(server), bus = Bus.audio(server, 2), levels = Bus.control(server, probeChannels), probe, values;
    if (known) { startWave.(bus, group, [\freq, 110]) };
    probe = Synth(\strataCheckWaveLevel, [\in, bus, \out, levels.index], group, \addToTail);
    h.awaitSync; 2.0.wait;
    probe.set(\t_reset, 1);
    4.0.wait;
    values = h.readBus(levels);
    check.(known and: { values[0] > levelFloor } and: { values[1] < (values[0] * subsonicCeiling) },
        "wave: below 8 Hz the voice peaks under % of its peak (at 110 Hz: below 8 Hz % of a peak of %)".format(
            subsonicCeiling, values[1].round(0.0001), values[0].round(0.0001)));
    group.free; h.awaitSync; bus.free; levels.free;
}.value;

// "wave: the eight tables play within 3 dB of each other": at 220 Hz, at
// the defaults but morphDepth 0 (no wander), one \strataWave at each table's
// place (morph k / (waveBankSize - 1)), the RMS of each left channel over
// the same 2 s window within tableSpreadDb of the loudest, each above
// levelFloor. The level at the defaults' morph 0.3 is shown beside them
// (not checked)
{
    var size = if (known) { engine.waveBankSize } { 2 };
    var morphs = ((0 .. (size - 1)) / (size - 1)) ++ [0.3];
    var group = Group.tail(server), buses = morphs.collect({ Bus.audio(server, 2) });
    var levels = Bus.control(server, morphs.size * probeChannels), probes, rms, tables, spreadDb;
    if (known) { morphs.do({ arg morph, index; startWave.(buses[index], group, [\freq, 220, \morph, morph, \morphDepth, 0]) }) };
    probes = buses.collect({ arg bus, index;
        Synth(\strataCheckWaveLevel, [\in, bus, \out, levels.index + (index * probeChannels), \from, 0.5, \to, 2.5], group, \addToTail) });
    h.awaitSync; 0.2.wait;
    server.makeBundle(0.1, { probes.do(_.set(\t_reset, 1)) });
    3.0.wait;
    rms = h.readBus(levels).clump(probeChannels).collect({ arg values; windowRms.(values, 2)[0] });
    tables = rms.drop(-1);
    spreadDb = (tables.maxItem.max(1e-9) / tables.minItem.max(1e-9)).ampdb;
    check.(known and: { tables.size == engine.waveBankSize } and: { tables.every({ arg each; each > levelFloor }) }
        and: { spreadDb <= tableSpreadDb },
        "wave: the eight tables play within 3 dB of each other (RMS at 220 Hz, morph % : %; % dB from the quietest to the loudest, at most %; at morph 0.3: %)".format(
            morphs.drop(-1).round(0.001), tables.round(0.0001), spreadDb.round(0.01), tableSpreadDb, rms.last.round(0.0001)));
    group.free; h.awaitSync; buses.do(_.free); levels.free;
}.value;

// "wave: morph 0 and 1 both play, and they differ": at 220 Hz with
// morphDepth 0 (no wander), over the same 2 s window, morph 0 (the sine)
// against morph 1 (the brightest table): both above levelFloor, and the
// share of the left channel's energy above the fourth harmonic (two 990 Hz
// highpasses) at least morphMinimumShare greater at morph 1. Its spectrum
// is what differs, not its level (the tables play at matched level: the
// controller's ruling at 1f's review, which replaced a level difference here)
{
    var group = Group.tail(server), buses = 2.collect({ Bus.audio(server, 2) }), levels = Bus.control(server, 2 * probeChannels);
    var probes, rms, shares;
    if (known) { [0, 1].do({ arg morph, index; startWave.(buses[index], group, [\freq, 220, \morph, morph, \morphDepth, 0]) }) };
    probes = buses.collect({ arg bus, index;
        Synth(\strataCheckWaveLevel, [\in, bus, \out, levels.index + (index * probeChannels), \from, 0.5, \to, 2.5, \high, 990],
            group, \addToTail) });
    h.awaitSync; 0.2.wait;
    server.makeBundle(0.1, { probes.do(_.set(\t_reset, 1)) });
    3.0.wait;
    rms = h.readBus(levels).clump(probeChannels).collect({ arg values; windowRms.(values, 2) });
    shares = rms.collect({ arg each; (each[1] / each[0].max(1e-9)).squared });
    check.(known and: { rms.every({ arg each; each[0] > levelFloor }) } and: { (shares[1] - shares[0]) >= morphMinimumShare },
        "wave: morph 0 and 1 both play, and they differ (at 220 Hz: RMS morph 0 %, morph 1 %; share of the energy above the fourth harmonic, morph 0 %, morph 1 %, at least % more)".format(
            rms[0][0].round(0.0001), rms[1][0].round(0.0001), shares[0].round(0.001), shares[1].round(0.001), morphMinimumShare));
    group.free; h.awaitSync; buses.do(_.free); levels.free;
}.value;

// "wave: the bank's cap keeps every harmonic it reads under the mute ratio
// and moves with no step" (#1978): waveBankCap, the method the def builds
// its cap from, evaluated on Floats on a grid of a cent from 20 Hz to the
// limit (additiveMuteRatio x the sample rate) at detune 0, the default and
// the range's top: wherever the cap lets the position go (0 to the cap),
// the tables read (a table and the next) hold no harmonic whose top
// oscillator (the pitch x 1 + 2 detune) reaches the limit; it never rises
// with the pitch nor moves more than capStepLimit between two cents (its
// steepest slope is two tables an octave, 0.0017 a cent); and at and under
// the pitch where it first bites (capFirstBite, the brightest table's 64th
// harmonic at the limit half an octave higher) it stays at or above the
// bank's top position (waveBankSize - 1.001), so the def is unchanged there
{
    var known = engine.respondsTo(\waveBankCap), sr = server.sampleRate, limit, span, reaches, reachOf, failures = List.new;
    var capStepLimit = 0.002, detunes = [0, 0.003, 0.02], capFirstBite, cents;
    limit = sr * engine.additiveMuteRatio;
    span = engine.waveBankSize - 1.001;
    // each table's highest harmonic (its last non-zero amplitude)
    reaches = engine.waveBankSpectra.collect({ arg spectrum; spectrum.size - (spectrum.reverse.indexOfGreaterThan(0) ? spectrum.size) });
    // the highest harmonic of every table a position from 0 to cap reads
    reachOf = { arg cap; reaches.copyRange(0, (cap.ceil.asInteger).clip(0, reaches.size - 1)).maxItem };
    capFirstBite = limit / (reaches.last * (2 ** 0.5));
    cents = (0, 1 .. ((limit / 20).log2 * 1200).floor.asInteger);
    if (known) { detunes.do({ arg detune;
        var last;
        cents.do({ arg cent;
            var freq = 20 * (2 ** (cent / 1200)), top = freq * (1 + (2 * detune)), cap = engine.waveBankCap(freq, detune, sr);
            if ((reachOf.(cap) * top) >= limit and: { top < limit }) { failures.add([freq.round(0.01), detune, cap, \limit]) };
            if (last.notNil and: { (cap > (last + 1e-9)) or: { (last - cap) > capStepLimit } }) {
                failures.add([freq.round(0.01), detune, cap, last, \step]) };
            if ((top <= capFirstBite) and: { cap < span }) { failures.add([freq.round(0.01), detune, cap, \belowBite]) };
            last = cap;
        });
    }) };
    check.(known and: { failures.isEmpty },
        "wave: the bank's cap keeps every harmonic it reads under the mute ratio and moves with no step (from 20 Hz to % Hz a cent apart at detune %; first bite % Hz; failures %: %)".format(
            limit, detunes, capFirstBite.round(0.1), failures.size, failures.keep(6)));
}.value;

// "wave: at morph 1, no detune and no wander, nothing below the fundamental
// reaches -60 dB of it" (#1978's acceptance check): one \strataWave a pitch
// on a private bus, the pitch the def's freq (20-2000 Hz) times bend and
// the note's bend, each a case whose harmonics (1 to the brightest table's
// 64) fold below it at the sample rate (pitches under about 738 Hz have
// none: they keep half and three quarters of the pitch, as every pitch
// does). Each band (four cascaded BPFs, bandShare of its frequency wide,
// between bandWidths' two ends: a 10 Hz band at 82.5 Hz lets 110 Hz's
// fundamental through at -55 dB, and a 2 Hz band still rings with the
// start at -64 dB a second later) of the left channel against the
// fundamental's, over 1.5 s from 1 s after the start.
// "wave: above the limit the voice is muted": the pitch 1900 x 16 (the
// note's bend's top), whose oscillators are past additiveMuteRatio x the
// sample rate, against 1900 Hz's level
{
    var sr = server.sampleRate, aliasCeilingDb = -60, muteCeilingDb = -60, bandShare = 0.02, bandWidths = [4, 10], maxBands = 24;
    // [freq, bend, noteBend]
    var cases = [[110, 1, 1], [440, 1, 1], [880, 1, 1], [1046.5, 1, 1], [1320, 1, 1], [1900, 1, 1], [2000, 1, 1],
        [1900, 2, 1], [1900, 1, 4], [1900, 2, 4], [1900, 1, 10]];
    var muteCase = [1900, 1, 16];
    var fold = { arg freq; var folded = freq % sr; if (folded > (sr / 2)) { sr - folded } { folded } };
    var bandsOf = { arg pitch; var bands = List.new;
        ((1 .. 64).collect({ arg k; fold.(k * pitch) }) ++ [pitch * 0.5, pitch * 0.75]).do({ arg each;
            if ((each >= 30) and: { each < (pitch * 0.95) } and: { bands.every({ arg band; (band - each).abs > 2 }) }) { bands.add(each) } });
        bands.sort.keep(maxBands - 1).asArray };
    var all = cases ++ [muteCase], pitches = all.collect({ arg each; each[0] * each[1] * each[2] });
    var bandLists = pitches.collect({ arg pitch; [pitch] ++ bandsOf.(pitch) });
    var group = Group.tail(server), buses = all.collect({ Bus.audio(server, 2) });
    var energies = Bus.control(server, all.size * (maxBands + 1)), probes, values, results, mute;
    SynthDef(\strataCheckWaveBands, { arg in, out, t_reset = 0;
        var sig = In.ar(in, 2)[0], reset = T2A.ar(t_reset), freqs = \freqs.kr(1000 ! maxBands);
        Out.kr(out, A2K.kr(freqs.collect({ arg freq; var band = sig;
            4.do({ band = BPF.ar(band, freq, ((freq * bandShare).clip(bandWidths[0], bandWidths[1]) / freq.max(1)).min(1)) });
            Integrator.ar(band.squared, 1 - reset) }) ++ [Integrator.ar(sig.squared, 1 - reset)]));
    }).add;
    h.awaitSync;
    all.do({ arg each, index;
        startWave.(buses[index], group, [\freq, each[0], \bend, each[1], \noteBend, each[2], \morph, 1, \detune, 0, \morphDepth, 0]) });
    probes = bandLists.collect({ arg bands, index;
        Synth(\strataCheckWaveBands, [\in, buses[index], \out, energies.index + (index * (maxBands + 1)),
            \freqs, bands ++ (bands.last ! (maxBands - bands.size))], group, \addToTail) });
    h.awaitSync; 1.0.wait;
    probes.do(_.set(\t_reset, 1));
    1.5.wait;
    values = h.readBus(energies).clump(maxBands + 1);
    // [pitch, the loudest band below it (Hz), its level against the fundamental (dB)]
    results = cases.collect({ arg each, index; var bands = bandLists[index], row = values[index];
        var db = (1 .. (bands.size - 1)).collect({ arg band; (row[band].max(1e-30) / row[0].max(1e-30)).log10 * 10 });
        var loudest = db.maxIndex;
        [pitches[index], loudest !? { bands[loudest + 1].round(0.1) }, loudest !? { db[loudest].round(0.1) } ? -999] });
    check.(results.every({ arg each; each[2] < aliasCeilingDb }),
        "wave: at morph 1, no detune and no wander, nothing below the fundamental reaches % dB of it ([pitch, loudest band below it, dB]: %)".format(
            aliasCeilingDb, results));
    mute = (values.last[maxBands].max(1e-30) / values[cases.indexOfEqual(muteCase.copy.put(2, 1))][maxBands].max(1e-30)).log10 * 10;
    check.(mute < muteCeilingDb,
        "wave: above the limit the voice is muted (% Hz against 1900 Hz: % dB, under %)".format(pitches.last, mute.round(0.1), muteCeilingDb));
    group.free; h.awaitSync; buses.do(_.free); energies.free;
}.value;

// "wave: a glide across the cap's range moves its brightness smoothly":
// one \strataWave at morph 1, detune 0 (the detuned copies' beating swings
// the share by 0.3 on its own) and no wander, its freq on a control bus
// gliding exponentially from 150 to 2400 Hz over glideSeconds
// (across the cap's first bite and every place it changes slope), and the
// share of its left channel's energy above the fourth harmonic (two
// highpasses at 4.5 times the pitch, which they follow from the bus, so
// the share is the timbre's, not harmonics crossing a fixed frequency;
// each energy a Lag of 0.5 s, a time constant of 72 ms: a shorter one
// follows each period's edges) never moving more than shareStepCeiling in
// 0.1 s. The share is 0.56 on the brightest table, 0.98 on the formant's
// and 0.12 on the soft saw's: the cap, moving a table each half octave at
// its steepest, moves it under 0.1 in 0.1 s of this glide, where a cap that
// stepped from table to table moves it 0.3 and more
{
    var glideSeconds = 8, shareStepCeiling = 0.2;
    var group = Group.tail(server), bus = Bus.audio(server, 2), freqBus = Bus.control(server, 1), out = Bus.control(server, 3);
    var wave, glide, probe, values;
    SynthDef(\strataCheckWaveGlide, { arg in, out, freqBus, t_reset = 0;
        var sig = In.ar(in, 2)[0], cutoff = In.kr(freqBus) * 4.5, high = HPF.ar(HPF.ar(sig, cutoff), cutoff);
        var share = A2K.kr(Lag.ar(high.squared, 0.5)) / A2K.kr(Lag.ar(sig.squared, 0.5)).max(1e-12);
        Out.kr(out, [Peak.kr((share - DelayN.kr(share, 0.1, 0.1)).abs, t_reset), share,
            Peak.kr(CheckBadValues.ar(sig, 0, 0) > 0, t_reset)]);
    }).add;
    SynthDef(\strataCheckWaveFreq, { arg out, t_go = 0, seconds = 4;
        Out.kr(out, EnvGen.kr(Env([150, 150, 2400], [0, seconds], \exp), t_go));
    }).add;
    h.awaitSync;
    glide = Synth(\strataCheckWaveFreq, [\out, freqBus, \seconds, glideSeconds], group);
    wave = startWave.(bus, group, [\morph, 1, \detune, 0, \morphDepth, 0]);
    wave.map(\freq, freqBus);
    probe = Synth(\strataCheckWaveGlide, [\in, bus, \out, out, \freqBus, freqBus], group, \addToTail);
    h.awaitSync; 1.0.wait;
    probe.set(\t_reset, 1);
    glide.set(\t_go, 1);
    (glideSeconds + 0.3).wait;
    values = h.readBus(out);
    check.((values[0] <= shareStepCeiling) and: { values[2] == 0 },
        "wave: a glide from 150 to 2400 Hz at morph 1, detune 0, moves its brightness smoothly (the share above the fourth harmonic moved at most % in 0.1 s, at most %; share at 2400 Hz %; bad %)".format(
            values[0].round(0.001), shareStepCeiling, values[1].round(0.001), values[2]));
    group.free; h.awaitSync; bus.free; freqBus.free; out.free;
}.value;

// "wave: the extra notes read the bank": voice 0 on the wave type holds a
// three-note chord: three \strataWave note synths (each moved to a private
// bus of its own for the measure), each finite and above levelFloor, and
// morph sent voice-wide reaches all three
{
    var voice = 0, slots = [1, 2, 3], notes, buses, levels, probes, group, values, morphs, defs;
    if (known) { command.(\setVoiceType, voice, typeIndex) };
    command.(\setGrainSource, voice, 0);
    command.(\voiceOn, voice, 110.0, 0.2, 0.0, 0.1, 10.0, 1.0);
    command.(\setVoiceParam, voice, \attackTime, 0.01);
    command.(\setNotePool, engine.notePoolMax);
    slots.do({ arg slot;
        command.(\noteExpression, voice, slot, 1.0, 1.0, 0.0, 0.0, 0.0);
        command.(\noteOn, voice, slot, 60.0 + slot, 220.0 + (slot * 55), 1.0, 1.0);
    });
    h.awaitSync; 0.1.wait;
    notes = slots.collect({ arg slot; engine.noteRecord(voice, slot)[\synth] });
    defs = notes.collect({ arg synth; synth !? { synth.defName.asSymbol } });
    group = Group.after(engine.voiceGroup);
    buses = slots.collect({ Bus.audio(server, 2) });
    levels = Bus.control(server, slots.size * probeChannels);
    notes.do({ arg synth, index; synth !? { synth.set(\out, buses[index]) } });
    probes = slots.collect({ arg slot, index;
        Synth(\strataCheckWaveLevel, [\in, buses[index], \out, levels.index + (index * probeChannels)], group) });
    h.awaitSync; 0.3.wait;
    probes.do(_.set(\t_reset, 1));
    1.0.wait;
    values = h.readBus(levels).clump(probeChannels);
    command.(\setVoiceParam, voice, \morph, 0.9);
    h.awaitSync;
    morphs = notes.collect({ arg synth; synth !? { h.getControl(synth, \morph) } });
    check.(known and: { defs.every(_ == \strataWave) }
        and: { engine.synths[engine.voiceKey(voice)] !? { arg synth; synth.defName.asSymbol == \strataWave } ? false }
        and: { values.every({ arg each; (each[2] == 0) and: { each[0] > levelFloor } and: { each[0] < levelCeiling } }) }
        and: { morphs.every({ arg morph; morph.notNil and: { (morph - 0.9).abs < 1e-6 } }) },
        "wave: the extra notes read the bank (note defs %, [peak, bad] %, morph after a voice-wide 0.9 %)".format(
            defs, values.collect({ arg each; [each[0].round(0.0001), each[2]] }), morphs));
    group.free;
    h.stopAllVoices;
    buses.do(_.free); levels.free;
    command.(\setNotePool, 0);
    command.(\setVoiceType, voice, voice);
}.value;
h.stopAllVoices;
}
