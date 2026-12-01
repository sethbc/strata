// tools/factory/render/cuts/beat.scd: the cuts set's beat.wav. Two bars at
// 96 BPM on a sixteenth grid, exactly 5 s (240,000 frames), mono: a kick, a
// snare (with ghost notes) and closed and open hats. Every sixteenth is a
// hit or a rest starting on its grid frame (7,500 frames apart, placed to
// the sample by OffsetOut), so 16 equal slices fall on the 15,000-frame
// eighth-note cuts. Seeded: two renders on one SuperCollider version are
// identical bytes.
// Run: tools/factory/render.sh tools/factory/render/cuts/beat.scd <out.wav>
(
var out = thisProcess.argv[0], score = thisProcess.argv[1];
var rate = 48000, block = 64, seed = 9601;
var bpm = 96, sixteenth = 60 / bpm / 4, steps = 32, seconds = steps * sixteenth;
// one string a voice, a character a sixteenth: x a hit, g a ghost, . a rest
var pattern = (
	kick:  "x..x...x.xx.....x..x.....x.x....",
	snare: "....x.......x.......x..g....xg.g",
	hat:   "xxx.x.x.x.x.xx..x.x.x.x...x.x...",
	open:  "..............x...............x."
);
var levels = (kick: 0.65, snare: 0.42, hat: 0.09, open: 0.1);
var defs, events = List.new;

defs = [
	SynthDef(\cutsKick, { |amp = 0.5|
		var env, pitch, body, click;
		RandSeed.ir(1, seed);
		env = EnvGen.ar(Env.perc(0.002, 0.34, curve: -5), doneAction: 2);
		pitch = EnvGen.ar(Env([150, 52, 44], [0.05, 0.3], \exp));
		body = SinOsc.ar(pitch, 0.5pi) * env;
		click = HPF.ar(WhiteNoise.ar, 2000) * EnvGen.ar(Env.perc(0.0005, 0.006)) * 0.3;
		OffsetOut.ar(0, (body + click) * amp);
	}),
	SynthDef(\cutsSnare, { |amp = 0.3|
		var tone, noise;
		RandSeed.ir(1, seed + 1);
		tone = SinOsc.ar(EnvGen.ar(Env([240, 185], [0.04], \exp))) * EnvGen.ar(Env.perc(0.001, 0.09));
		noise = BPF.ar(WhiteNoise.ar, 3200, 0.9) * EnvGen.ar(Env.perc(0.001, 0.17, curve: -4), doneAction: 2);
		OffsetOut.ar(0, (tone * 0.6 + (noise * 1.4)) * amp);
	}),
	SynthDef(\cutsHat, { |amp = 0.07, decay = 0.045|
		var noise;
		RandSeed.ir(1, seed + 2);
		noise = HPF.ar(WhiteNoise.ar, 7000) + (BPF.ar(WhiteNoise.ar, 10500, 0.3) * 0.5);
		OffsetOut.ar(0, noise * EnvGen.ar(Env.perc(0.001, decay, curve: -6), doneAction: 2) * amp);
	})
];

thisThread.randSeed = seed;
steps.do { |step|
	var time = step * sixteenth;
	if(pattern[\kick][step] == $x) { events.add([time, \cutsKick, [\amp, levels[\kick]]]) };
	switch(pattern[\snare][step],
		$x, { events.add([time, \cutsSnare, [\amp, levels[\snare]]]) },
		$g, { events.add([time, \cutsSnare, [\amp, levels[\snare] * rrand(0.25, 0.35)]]) }
	);
	if(pattern[\hat][step] == $x) {
		events.add([time, \cutsHat, [\amp, levels[\hat] * rrand(0.6, 1.0), \decay, 0.045]])
	};
	if(pattern[\open][step] == $x) { events.add([time, \cutsHat, [\amp, levels[\open], \decay, 0.28]]) };
};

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
