// Bounded analysis of the four central windows in each channel of a slice.
// The measured periods select a single launch displacement for both channels.
StrataStretchAnalysis {
    *windowFrames { arg rate; ^(rate * 0.032).round.asInteger }
    *phaseBins { ^16 }
    *mapFrames { ^this.phaseBins.squared }
    *searchRadius { ^384 }

    // Signal.peak skips NaN. A nonfinite input propagates through
    // the native sum, including opposite infinities in one recording.
    *finiteSamples { arg samples;
        var sum = samples.integral;
        ^sum.isNaN.not and: {sum.abs != inf}
    }

    *matchesTable { arg actual, expected;
        ^actual.size == expected.size and: {this.finiteSamples(actual)}
            and: {this.finiteSamples(expected)} and: {(actual - expected).peak == 0}
    }

    *observation { arg samples, rate, cosineTable;
        var size = samples.size, limit = (rate / 80).floor.asInteger.min(size div: 2);
        var centered = samples - (samples.integral / size);
        var energy = centered.squared, power = energy.integral, offset = 1;
        var padded, spectrum, correlation, earlier, later, peaks, highest, chosen, fraction;
        if (power.isNaN or: {power == inf} or: {power < 1e-12}) { ^nil };
        while { offset < size } { energy = energy.copy.overDub(energy, offset); offset = offset * 2 };
        padded = centered.zeroPad(size * 2);
        spectrum = padded.fft(Signal.newClear(padded.size), cosineTable);
        correlation = (spectrum.real.squared + spectrum.imag.squared)
            .ifft(Signal.newClear(padded.size), cosineTable).real.copyRange(0, limit);
        earlier = energy.copyRange(size - 1 - limit, size - 1).reverse;
        later = power - (Signal[0] ++ energy.copyRange(0, limit - 1));
        correlation = correlation / (earlier * later).max(1e-32).sqrt;
        peaks = List.new(limit);
        ((rate / 4000).ceil.asInteger .. (limit - 1)).do({ arg lag;
            if ((correlation[lag] > correlation[lag-1]) and: {correlation[lag] > correlation[lag+1]}) {
                peaks.add(lag)
            }
        });
        if (peaks.isEmpty) { ^nil };
        highest = peaks.maxItem({ arg lag; correlation[lag] });
        chosen = peaks.detect({ arg lag; correlation[lag] >= (correlation[highest]-0.02).max(0.92) });
        if (chosen.isNil) { ^nil };
        fraction = 0.5 * (correlation[chosen-1] - correlation[chosen+1])
            / (correlation[chosen-1] + correlation[chosen+1] - (2 * correlation[chosen]));
        ^[rate / (chosen + fraction), (power/size).sqrt]
    }

    *carrier { arg windows, rate, cosineTable, proceed;
        var readings = Array.new(4);
        var pitch, levels, size = windows.first.size, phase, envelope, cosine, sine;
        windows.do({ arg window;
            if (proceed.notNil and: {proceed.value.not}) { ^nil };
            readings.add(this.observation(window, rate, cosineTable));
        });
        [[0,1,2], [0,1,3], [0,2,3], [1,2,3]].do({ arg indices;
            var trio = indices.collect({ arg i; readings[i] });
            if (pitch.isNil and: { trio.includes(nil).not }) {
                var values = trio.collect(_.first), rms = trio.collect(_.last);
                if ((values.maxItem <= (values.minItem * 1.02)) and: { rms.maxItem <= (rms.minItem * 2) }) {
                    pitch = values.sort[1]
                }
            }
        });
        if (pitch.isNil) { ^nil };
        phase = Signal.series(size, 0, 2pi * pitch / rate);
        envelope = Signal.hanningWindow(size);
        cosine = phase.cos * envelope;
        sine = phase.sin * envelope;
        levels = windows.collect({ arg window;
            var re = (cosine * window).integral, im = (sine * window).integral;
            (re.squared + im.squared).sqrt.max(1e-12).ampdb
        });
        if ((levels.maxItem - levels.minItem) > 1) { ^nil };
        ^pitch
    }

    *carriers { arg windows, rate, proceed;
        var size = this.windowFrames(rate), table, pitches;
        if ((size < 64) or: { size > 4096 } or: { windows.size != 2 }
            or: { windows.any({ arg side; side.size != 4 or: { side.any({ arg w; w.size != size or: {this.finiteSamples(w).not} }) } }) }) { ^nil };
        table = Signal.fftCosTable((size*2).nextPowerOfTwo);
        pitches = windows.collect({ arg side; this.carrier(side, rate, table, proceed) });
        ^pitches
    }

    // Each cell averages only observed carriers. The table runs left-bin
    // first, then right-bin. Store a displacement as a fraction of the
    // region that the reader can actually traverse.
    *pairedTable { arg pitches, rate, legalWidth, proceed;
        var radius = this.searchRadius, bins = this.phaseBins, offsets, weight, cosine, sine, penalty;
        var table = Signal.newClear(this.mapFrames), active = pitches.count(_.notNil);
        if (legalWidth <= 0 or: {active == 0}) { ^nil };
        offsets = Signal.series((2*radius)+1, radius.neg, 1);
        penalty = 2 - ((offsets / radius).squared * 0.015);
        weight = 1 / active;
        cosine = pitches.collect({ arg hz; hz !? { (offsets * (2pi * hz / rate)).cos } });
        sine = pitches.collect({ arg hz; hz !? { (offsets * (2pi * hz / rate)).sin } });
        table.size.do({ arg index;
            var cell = [index % bins, index div: bins], score = penalty, peak, winner, best;
            var phase = (cell + 0.5) * (2pi / bins);
            if (proceed.notNil and: { (index % bins) == 0 } and: {proceed.value.not}) { ^nil };
            pitches.do({ arg hz, lane; hz !? {
                score = score + (cosine[lane] * (phase[lane].cos * weight))
                              + (sine[lane] * (phase[lane].sin * weight));
            } });
            // Signal arithmetic is float32. Resolve close finalists using
            // the measured periods in double precision, then the lower k.
            peak = score.peak;
            winner = score.indexOf(peak);
            best = inf;
            while { score[winner] >= (peak - 0.000004) } {
                var k = winner - radius, distance = 0.015 * (k/radius).squared;
                pitches.do({ arg hz, lane; hz !? {
                    distance = distance + ((1 - ((k * 2pi * hz / rate) - phase[lane]).cos) * weight)
                } });
                if (distance < (best - 1e-13) or: {(distance - best).abs <= 1e-13 and: {k < table[index]}}) {
                    best = distance; table[index] = k;
                };
                score[winner] = 0;
                winner = score.indexOf(score.peak);
            };
            table[index] = table[index] / legalWidth;
        });
        // Both phase accumulators begin exactly at zero on a fresh scan.
        table[0] = 0;
        ^table
    }
}
