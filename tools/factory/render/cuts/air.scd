// tools/factory/render/cuts/air.scd: the cuts set's air.wav. 12 s (576,000
// frames), stereo: a slowly breathing A minor haze. It loops without a
// click because every part of it repeats every 12 s exactly: each
// partial's frequency and each swell's rate is a whole number of cycles in
// 12 s, so the frame after the last is the first again; the air noise,
// which never repeats, swells through a window that is silent at both
// ends. Each side has its own partials and phases, so the width is the
// point (the one stereo sample of the set). Seeded: two renders on one
// SuperCollider version are identical bytes.
// Run: tools/factory/render.sh tools/factory/render/cuts/air.scd <out.wav>
(
var out = thisProcess.argv[0], score = thisProcess.argv[1];
var rate = 48000, block = 64, seed = 1212, seconds = 12;
var cycle = 1 / seconds;  // every frequency is a whole multiple of this
// A minor: A2 E3 A3 C4 E4 G4 A4 (MIDI), each partial a pair a cycle or two
// apart, so they beat slowly
var notes = [45, 52, 57, 60, 64, 67, 69];
// The peak by construction: each side sums 14 partials of at most
// partialLevel (each swell is 0..1) and the noise, clipped to ±1 before
// noiseLevel, so 14 × 0.055 + 0.1 = 0.87, under -1 dBFS (0.891) whatever
// the phases and swells do
var partialLevel = 0.055, noiseLevel = 0.1;
var whole, partials, def;

whole = { |freq| (freq / cycle).round * cycle };
thisThread.randSeed = seed;
// [frequency, phase, swell rate, swell phase] for each side, from the seeded sclang generator
partials = 2.collect {
	notes.collect { |note|
		var freq = whole.(note.midicps);
		[
			[freq, rrand(0, 2pi), rrand(1, 3) * cycle, rrand(0, 2pi)],
			[freq + (rrand(1, 2) * cycle), rrand(0, 2pi), rrand(1, 3) * cycle, rrand(0, 2pi)]
		]
	}.flatten(1)
};

def = SynthDef(\cutsAir, {
	var sides, window;
	RandSeed.ir(1, seed);
	// 0 at the start and the end, 1 in the middle: (1 - cos) / 2 over 12 s
	window = 1 - SinOsc.ar(cycle, 0.5pi) * 0.5;
	sides = partials.collect { |side|
		var tones = side.collect { |p|
			// each swell 0..1, at a whole number of cycles in 12 s
			SinOsc.ar(p[0], p[1]) * (SinOsc.ar(p[2], p[3]) * 0.5 + 0.5)
		}.sum;
		var air = (BPF.ar(WhiteNoise.ar, 2600, 0.6) + (BPF.ar(WhiteNoise.ar, 5200, 0.8) * 0.5)).clip2(1);
		(tones * partialLevel) + (air * window * noiseLevel)
	};
	Out.ar(0, sides);
});

// scsynth writes one block past the score's last time, so the score ends
// a block early and the file holds exactly seconds × rate frames
Score([
	[0, ['/d_recv', def.asBytes]],
	[0, ['/s_new', \cutsAir, 1000, 0, 0]],
	[seconds - (block / rate), ['/c_set', 0, 0]]
]).recordNRT(score, out, nil, rate, "WAV", "int16",
	ServerOptions.new.numOutputBusChannels_(2).numInputBusChannels_(0).sampleRate_(rate).blockSize_(block),
	action: { |status|
		if(status != 0) { ("ERROR: scsynth exited " ++ status).postln };
		0.exit
	});
)
