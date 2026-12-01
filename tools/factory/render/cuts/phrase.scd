// tools/factory/render/cuts/phrase.scd: the cuts set's phrase.wav. Four
// bars at 96 BPM, exactly 10 s (480,000 frames), mono, in A minor with its
// key note A3 (MIDI 57): a soft FM pluck plays the melody over a quiet pad
// (Am, F, C over G, Am), and the phrase begins and ends on A3, its last
// note and the pad faded out before the end. Seeded: two renders on one
// SuperCollider version are identical bytes.
// Run: tools/factory/render.sh tools/factory/render/cuts/phrase.scd <out.wav>
(
var out = thisProcess.argv[0], score = thisProcess.argv[1];
var rate = 48000, block = 64, seed = 5701;
var bpm = 96, beat = 60 / bpm, bars = 4, seconds = bars * 4 * beat;
// the melody: [MIDI note, beats], four beats a bar, from A3 (57) to A3
var melody = [
	[57, 1], [60, 0.5], [64, 0.5], [62, 1], [60, 0.5], [59, 0.5],
	[57, 1.5], [55, 0.5], [53, 1], [57, 1],
	[64, 0.5], [62, 0.5], [60, 1], [55, 1], [59, 0.5], [60, 0.5],
	[59, 1], [57, 3]
];
var chords = [[45, 52, 57, 60], [41, 48, 53, 57], [43, 48, 52, 55], [45, 52, 57, 60]];
var defs, events = List.new, time = 0;

defs = [
	SynthDef(\cutsPluck, { |freq = 220, amp = 0.2, decay = 0.8|
		var env, index, modulator, carrier;
		RandSeed.ir(1, seed);
		env = EnvGen.ar(Env.perc(0.004, decay, curve: -4), doneAction: 2);
		index = EnvGen.ar(Env.perc(0.002, decay * 0.4)) * 2.2 + 0.3;
		modulator = SinOsc.ar(freq * 2) * freq * index;
		carrier = SinOsc.ar(freq + modulator) + (SinOsc.ar(freq * 0.5) * 0.25);
		OffsetOut.ar(0, LPF.ar(carrier, freq * 6) * env * amp);
	}),
	SynthDef(\cutsPad, { |freq = 110, amp = 0.03, sustain = 2.5|
		var env, saws;
		RandSeed.ir(1, seed + 1);
		env = EnvGen.ar(Env.linen(0.4, sustain - 0.8, 0.4, curve: \sin), doneAction: 2);
		saws = Saw.ar(freq * [1, 1.004, 0.997]).sum / 3;
		OffsetOut.ar(0, LPF.ar(saws, 900) * env * amp);
	})
];

thisThread.randSeed = seed;
melody.do { |note, index|
	var last = index == (melody.size - 1);
	// the last note decays within its three beats, before the file ends
	var decay = if(last) { beat * 2.6 } { (note[1] * beat * 1.6).max(0.35) };
	events.add([time, \cutsPluck, [\freq, note[0].midicps, \amp, 0.42 * rrand(0.85, 1.0), \decay, decay]]);
	time = time + (note[1] * beat);
};
chords.do { |chord, bar|
	chord.do { |note| events.add([bar * 4 * beat, \cutsPad, [\freq, note.midicps, \amp, 0.06, \sustain, 4 * beat]]) };
};
events = events.asArray.sort { |a, b| a[0] <= b[0] };

// scsynth writes one block past the score's last time, so the score ends
// a block early and the file holds exactly seconds × rate frames
Score(
	defs.collect { |def| [0, ['/d_recv', def.asBytes]] }
	++ events.collect { |event, index| [event[0], ['/s_new', event[1], 1000 + index, 0, 0] ++ event[2]] }
	++ [[seconds - (block / rate), ['/c_set', 0, 0]]]
).recordNRT(score, out, nil, rate, "WAV", "int16",
	ServerOptions.new.numOutputBusChannels_(1).numInputBusChannels_(0).sampleRate_(rate).blockSize_(block),
	action: { |status|
		if(status != 0) { ("ERROR: scsynth exited " ++ status).postln };
		0.exit
	});
)
