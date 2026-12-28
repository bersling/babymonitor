import Accelerate
import Foundation

/// Keeps two units in earshot of each other from howling.
///
/// A unit that plays what the other one hears closes a loop once they are close: the speaker
/// reaches the other unit's microphone and the sound comes around again, louder every time.
/// The operating system's echo cancellation can't help, since it only knows about sound the
/// microphone's own device plays.
///
/// So this looks for the unit's own recent output in what comes in. Finding it gives the delay of
/// the loop and how much of the output makes it back, and from that the highest volume
/// at which the sound dies out instead of building up.
///
/// How much makes it back depends on the pitch. Phones are most sensitive around 3 kHz, and there all of it can come
/// back while the average is far below. It howls at the worst pitch, so that one counts, not the average.
///
/// Everything goes out shifted up by a few hertz. Nobody notices on a voice, but it tells the
/// unit's own sound from one that just repeats in the room, like a fan, a hum or a melody, and it
/// keeps the loop from settling on one pitch. Where that isn't enough, the volume dips for a moment:
/// an echo gets quieter with it, the room doesn't care.
final class FeedbackGuard {
	/// The highest gain that is safe right now. Infinite while there is no loop.
	private(set) var limit = Float.infinity
	/// The volume is only down for a moment to find out whether there is a loop.
	var isTesting: Bool { dip != nil }

	/// How alike the incoming sound and the own output have to be, 0...1: over all pitches, and within one band.
	private let threshold: Float = 0.2, bandThreshold: Float = 0.6
	/// Within one band while there is a loop, to see it early when the volume goes up again.
	private let knownThreshold: Float = 0.4
	/// Part of the output that may come back. 0.25 takes 12 dB off every round.
	private let target: Float = 0.25
	/// The lowest the limit goes. Far enough for two phones side by side at full volume.
	private let floor: Float = 0.02
	private let maxGain: Float = 12
	/// Incoming sound above this (-17 dB) is a loop building up, even if it repeats itself.
	private let loud: Float = 0.14
	/// Below this (-70 dB) there's nothing to go by, and below the other (-55 dB) nothing whistles.
	private let silent: Float = 0.0003, quiet: Float = 0.0018
	/// While something plays and nothing comes back: wait this long, then rise by this much, in dB per second.
	private let patience: ClosedRange<Double> = 1.5...4, rise: Float = 10
	private static let shift = 8.0   // Hz
	/// Walking up to the other unit raises the pitch of the echo a little, enough to blur the
	/// comparison. These are the speeds to try, in m/s. Walking away isn't here: it lowers the pitch,
	/// and then a plain repeating tone could pass for the shifted output. The loop only fades then anyway.
	private static let speeds: [Float] = [0, 0.35, 0.7, 1.05, 1.4]

	// The comparison runs at half the sample rate, which covers voices and takes half the work.
	private static let rate = Wire.sampleRate / 2
	private static let size = 1 << 14
	private static let window = 4096                               // incoming sound to compare, 0.5 s
	private static let lags = Int(rate * 0.1)...Int(rate * 1.53)   // more than a chunk ... a full playback backlog
	private static let history = window + lags.upperBound
	/// 150...3900 Hz in twelve bands, as bins of the spectrum.
	private static let bands: [Range<Int>] = (0..<12).map { b in
		let edge = { (i: Int) in Int((150 + Double(i) * 312.5) / rate * Double(size)) }
		return edge(b)..<edge(b + 1)
	}

	private var heard = History(history)    // what came in
	private var played = History(history)   // what went out for it, on the same timeline
	private var shifter = FrequencyShifter(hertz: shift, rate: Wire.sampleRate)
	private let fft = RealFFT(size: size)
	private var lastGain: Float = 0
	private var clock = 0.0

	private struct Match { var lag: Int; var score: Float; var coupling: Float; var band: Int?; var repeats = false }
	/// Matches over all pitches and within one band, and how many times in a row they were there.
	private var wide = Streak(), whistle = Streak()
	private struct Streak {
		var first: Match?, last: Match?, hits = 0
		/// `steady`: at the delay of the first one, not just near the one before.
		mutating func add(_ match: Match?, steady: Bool) {
			guard let match = match else { self = Streak(); return }
			if let near = steady ? first : last, abs(match.lag - near.lag) <= (steady ? 2 : 3), near.band == match.band { hits += 1 } else { hits = 1; first = match }
			last = match
		}
	}
	/// How much of the output came back at the worst pitch, when the loop was last seen, and how long to wait since.
	private var loop: (lag: Int, coupling: Float, since: Double, seen: Double, wait: Double, tested: Double)?
	/// A dip to find out whether a match is an echo or the room repeating itself.
	private var dip: (match: Match, level: Float, before: Float, until: Double)?
	/// Until when the output of the last dip is part of the comparison.
	private var settled = 0.0
	/// How loud each band was lately, and how loud it was when a match turned out to be the room repeating itself.
	/// A howl would get louder than that.
	private var peaks = [Float](repeating: 0, count: 12), harmless = [Float](repeating: 0, count: 12)

	/// Returns `samples` at `gain`, or lower if that would howl.
	func process(_ samples: [Int16], gain: Float) -> [Float] {
		let input = samples.map { Float($0) / 32768 }
		heard.append(input)
		let seconds = Double(samples.count) / Wire.sampleRate
		clock += seconds
		look(seconds, gain)

		var out = shifter.process(input)
		let from = lastGain, to = min(gain, limit)
		for i in 0..<out.count {
			out[i] = max(-1, min(1, out[i] * (from + (to - from) * Float(i + 1) / Float(out.count))))
		}
		lastGain = to
		played.append(out)
		return out
	}

	/// Nothing came in for a while, between two presses of Talk.
	func rest(_ seconds: TimeInterval) { clock += seconds }

	// MARK: looking for the own output

	private func look(_ seconds: Double, _ gain: Float) {
		let recentSound = heard.values.suffix(Self.window)
		let loudness = vDSP.rootMeanSquare(recentSound)
		guard loudness > silent else { wide = Streak(); whistle = Streak(); return }
		let sounds = Sounds(self)

		for band in Self.bands.indices {
			// During a dip only the end counts, when a howl in another band has died down too.
			let fading = dip.map { clock < $0.until - Double($0.match.lag) / Self.rate - 0.3 } ?? false
			peaks[band] = fading ? 0 : max(peaks[band] * 0.97, sounds.level(band))
			harmless[band] *= 0.9998   // half in five minutes
		}

		if let dip = dip {
			guard clock >= dip.until else { return }
			self.dip = nil
			whistle = Streak()
			// The output was far lower for a while. If about as much came in, the output wasn't the reason.
			let after = sounds.measure(dip.match)
			let asMuch = after.coupling > dip.match.coupling * pow(min(gain, dip.before) / limit, 0.7)
				|| sounds.level(dip.match.band!) > dip.level * 0.5
			if after.score > dip.match.score * 0.5 && asMuch {
				limit = dip.before   // there may be a loop at another delay
				repeating()
			} else {
				found(dip.match.coupling, at: dip.match.lag)
			}
			return
		}

		// Three times in a row at the same delay, or it's a coincidence. More in a room that repeats itself.
		wide.add(sounds.match(mayRepeat: loudness < loud), steady: false)
		if let match = wide.last, wide.hits >= (match.repeats ? 5 : 3) { found(sounds.worst(match), at: match.lag); return }

		// A howl is a narrow whistle. Over all pitches it hardly counts, in its own band it's all there is. But two
		// sounds with a single pitch easily look alike, so here the delay has to stay exactly the same for longer than
		// the comparison is.
		whistle.add(loudness > quiet && wide.last == nil && clock > settled ? sounds.whistle(after: whistle.first) : nil, steady: true)
		if let match = whistle.last, whistle.hits >= 8 {
			if let loop = loop, abs(match.lag - loop.lag) <= 400 {
				// As loud as ever after seconds at the lowest volume: that's not an echo.
				if clock - loop.since > 2.5 && limit <= floor * 4 && match.coupling * limit > 0.7 { limit = .infinity; self.loop = nil; repeating() }
				else { found(sounds.worst(match), at: match.lag) }
				return
			} else if target / match.coupling < min(gain, limit) * 0.7 && min(gain, limit) > floor * 8 {
				dip = (match, sounds.level(match.band!), limit, clock + Double(2 * match.lag + Self.window) / Self.rate + 0.2)   // twice around
				limit = max(floor, min(gain, limit) / 100)   // a howl at full strength survives anything less
				return
			}
		}

		// Something plays and nothing comes back.
		guard let loop = loop, clock - loop.seen > loop.wait else { return }
		// In a quiet room an echo is too faint to tell, so stay well below the point where it would build up.
		if loudness < quiet && limit * loop.coupling > 0.4 { return }
		if limit * loop.coupling < 0.7 { limit *= pow(10, rise * Float(seconds) / 20); return }
		// Here the echo would be easy to see. If it doesn't show for a while, there's no loop any more.
		self.loop!.tested += seconds
		if loop.tested > 1.5 { limit = .infinity; self.loop = nil }
	}

	/// It was the room repeating itself.
	private func repeating() {
		whistle = Streak()
		for band in Self.bands.indices { harmless[band] = max(harmless[band], peaks[band]) }
		settled = clock + Double(Self.history) / Self.rate
	}

	private func found(_ coupling: Float, at lag: Int) {
		// It's still there after another try, so take longer until the next one.
		let wait = loop.map { clock - $0.seen > $0.wait ? min(patience.upperBound, $0.wait * 1.6) : $0.wait } ?? patience.lowerBound
		loop = (lag, coupling, loop?.since ?? clock, clock, wait, 0)
		limit = min(limit, max(floor, target / coupling))
	}

	/// What came in and what went out, ready to compare.
	private final class Sounds {
		private let g: FeedbackGuard, fft: RealFFT
		private let now: RealFFT.Spectrum, output: RealFFT.Spectrum
		private let outputSound: [Float]
		private lazy var past = fft.forward(g.heard.values + [Float](repeating: 0, count: size - history))
		private var references: [Int: (output: Reference, compared: (score: [Float], coupling: [Float]))] = [:]

		init(_ g: FeedbackGuard) {
			self.g = g
			fft = g.fft
			now = g.recent(at: 0)
			// `played` is still one chunk behind `heard`
			let behind = g.heard.count - g.played.count
			outputSound = Array(g.played.values.dropFirst(behind)) + [Float](repeating: 0, count: behind)
			output = fft.forward(outputSound + [Float](repeating: 0, count: size - history))
		}

		private func inBand(_ band: Int) -> (score: [Float], coupling: [Float]) {
			if let known = references[band] { return known.compared }
			let reference = Reference(fft, output.only(bands[band]))
			let compared = reference.compare(now.only(bands[band]))
			references[band] = (reference, compared)
			return compared
		}

		func level(_ band: Int) -> Float {
			let bins = bands[band]
			return (vDSP.sumOfSquares(now.re[bins]) + vDSP.sumOfSquares(now.im[bins])).squareRoot()
		}

		/// The delay at which the incoming sound looks most like the own output, how alike the two are,
		/// and the part of the output that came back.
		func match(mayRepeat: Bool) -> Match? {
			// Flatten the spectrum of the incoming sound and treat the output the same way. Otherwise a few
			// strong overtones of a voice drown the rest, and they look alike at any delay.
			guard let flat = g.flattening(now) else { return nil }
			let reference = Reference(fft, output.scaled(flat))
			// A room that repeats itself, with a heartbeat app or a drum loop, looks like its own past just as
			// much as like the shifted output. The real echo only looks like the output.
			lazy var before = Reference(fft, past.scaled(flat))
			var best: Match?, unsure = false
			for speed in speeds {
				let spectrum = (speed == 0 ? now : g.recent(at: speed)).scaled(flat)
				let found = reference.compare(spectrum)
				lazy var repeats = blockPeaks(before.compare(spectrum).score)
				for lag in lags where found.score[lag] > max(g.threshold, best?.score ?? 0) {
					if mayRepeat && repeats[lag / block] > found.score[lag] * 0.6 { unsure = true; continue }
					best = Match(lag: lag, score: found.score[lag], coupling: found.coupling[lag], band: nil)
				}
			}
			best?.repeats = unsure
			return best
		}

		/// The same within one band of pitches.
		func whistle(after first: Match?) -> Match? {
			var best: Match?
			let near = g.loop.map { $0.lag - 400...$0.lag + 400 }
			for band in bands.indices where level(band) > g.harmless[band] * 2 {   // 6 dB
				let found = inBand(band)
				for lag in lags where found.score[lag] > max(near?.contains(lag) == true ? g.knownThreshold : g.bandThreshold, best?.score ?? 0) {
					best = Match(lag: lag, score: found.score[lag], coupling: found.coupling[lag], band: band)
				}
			}
			// The pitch shift makes a steady howl repeat itself every 1/8 s, so it looks alike at several delays.
			// Stay with the first one as long as it's about as good.
			if let first = first, let band = first.band, let top = best {
				let found = inBand(band)
				let lag = (max(lags.lowerBound, first.lag - 2)...min(lags.upperBound, first.lag + 2)).max { found.score[$0] < found.score[$1] }!
				if found.score[lag] > top.score * 0.85 { best = Match(lag: lag, score: found.score[lag], coupling: found.coupling[lag], band: band) }
			}
			return best
		}

		/// The same match again with the sound of now.
		func measure(_ match: Match) -> (score: Float, coupling: Float) {
			let found: (score: [Float], coupling: [Float])
			if let band = match.band { found = inBand(band) } else {
				guard let flat = g.flattening(now) else { return (0, 0) }
				found = Reference(fft, output.scaled(flat)).compare(now.scaled(flat))
			}
			let near = max(lags.lowerBound, match.lag - 16)...min(lags.upperBound, match.lag + 16)
			let at = near.max { found.score[$0] < found.score[$1] }!
			return (found.score[at], found.coupling[at])
		}

		/// How much of the output comes back at the pitch where it's most.
		func worst(_ match: Match) -> Float {
			var most = match.coupling
			for band in bands.indices {
				var there = match
				there.band = band
				let found = measure(there)
				if found.score > g.bandThreshold { most = max(most, found.coupling) }
			}
			return most
		}
	}

	private static let block = 128
	/// The highest score within about 50 ms of each block of 16 ms. A sound that repeats itself also
	/// looks like the output a little before and after the repeat.
	private static func blockPeaks(_ score: [Float]) -> [Float] {
		let peaks = stride(from: 0, to: score.count, by: block).map { score[$0..<min($0 + block, score.count)].max()! }
		return peaks.indices.map { peaks[max(0, $0 - 3)...min(peaks.count - 1, $0 + 3)].max()! }
	}

	/// The last half second of incoming sound as a listener at that walking speed would have heard it.
	private func recent(at speed: Float) -> RealFFT.Spectrum {
		var y = [Float](repeating: 0, count: Self.size)
		let start = Self.lags.upperBound
		if speed == 0 {
			for i in start..<Self.history { y[i] = heard.values[i] }
		} else {
			let middle = Float(start + Self.window / 2), stretch = speed / 343
			for i in start..<Self.history {
				let at = Float(i) - (Float(i) - middle) * stretch
				let whole = min(Self.history - 2, Int(at)), part = at - Float(whole)
				y[i] = heard.values[whole] * (1 - part) + heard.values[whole + 1] * part
			}
		}
		return fft.forward(y)
	}

	private func flattening(_ s: RealFFT.Spectrum) -> [Float]? {
		let half = Self.size / 2, radius = 8
		var sum = [Float](repeating: 0, count: half + 1)
		for k in 0..<half { sum[k + 1] = sum[k] + s.re[k] * s.re[k] + s.im[k] * s.im[k] }
		let power = (0..<half).map { k -> Float in
			let lo = max(0, k - radius), hi = min(half, k + radius + 1)
			return (sum[hi] - sum[lo]) / Float(hi - lo)
		}
		let top = power.max() ?? 0
		guard top > 1e-6 else { return nil }
		let band = Int(150 / Self.rate * Double(Self.size))...Int(3600 / Self.rate * Double(Self.size))
		return (0..<half).map { band.contains($0) ? 1 / (power[$0] + top * 1e-5).squareRoot() : 0 }
	}

	/// A stretch of sound to find something in.
	private struct Reference {
		let fft: RealFFT
		let spectrum: RealFFT.Spectrum
		let energy: [Float]   // running sum

		init(_ fft: RealFFT, _ spectrum: RealFFT.Spectrum) {
			self.fft = fft
			self.spectrum = spectrum
			var sum = [Float](repeating: 0, count: size + 1)
			for (i, v) in fft.inverse(spectrum).enumerated() { sum[i + 1] = sum[i] + v * v }
			energy = sum
		}

		/// For every delay: how alike `y` and this sound are, and how much of this sound is in `y`.
		func compare(_ y: RealFFT.Spectrum) -> (score: [Float], coupling: [Float]) {
			let alike = fft.inverse(y.correlated(with: spectrum))
			let loudness = y.energy / Float(size)
			let quiet = max(energy[size] * 1e-6, .leastNormalMagnitude)
			var score = [Float](repeating: 0, count: lags.upperBound + 8), coupling = score
			for lag in lags {
				let from = lags.upperBound - lag
				let own = energy[from + window] - energy[from]
				guard own > quiet else { continue }
				// The true delay falls between two samples, so look there too.
				let between = 0.625 * (alike[lag] + alike[lag + 1]) - 0.156 * (alike[lag - 1] + alike[lag + 2])
					+ 0.031 * (alike[lag - 2] + alike[lag + 3])
				let c = max(abs(alike[lag]), abs(between))
				score[lag] = min(1, c / (own * loudness).squareRoot())
				coupling[lag] = c / own
			}
			return (score, coupling)
		}
	}
}

/// The last `length` samples of a sound at half its sample rate, oldest first.
private struct History {
	private(set) var values: [Float]
	private(set) var count = 0   // samples ever appended
	private var tail = [Float](repeating: 0, count: 14)
	private var odd = false
	/// Half-band low-pass, 15 taps.
	private static let filter: [Float] = [-0.0052, 0, 0.0253, 0, -0.0758, 0, 0.3056, 0.5, 0.3056, 0, -0.0758, 0, 0.0253, 0, -0.0052]

	init(_ length: Int) { values = [Float](repeating: 0, count: length) }

	mutating func append(_ new: [Float]) {
		let all = tail + new
		var half: [Float] = []
		half.reserveCapacity(new.count / 2 + 1)
		var i = odd ? 1 : 0
		while i < new.count {
			var v: Float = 0
			for t in 0..<15 { v += Self.filter[t] * all[i + t] }
			half.append(v)
			i += 2
		}
		odd = (i - new.count) == 1
		tail = Array(all.suffix(14))
		count += half.count
		values.append(contentsOf: half)
		values.removeFirst(half.count)
	}
}

/// vDSP's real FFT with its scale factors taken out.
private final class RealFFT {
	struct Spectrum {
		var re: [Float], im: [Float]   // without the Nyquist bin

		func scaled(_ w: [Float]) -> Spectrum {
			Spectrum(re: vDSP.multiply(re, w), im: vDSP.multiply(im, w))
		}
		func only(_ bins: Range<Int>) -> Spectrum {
			var s = Spectrum(re: [Float](repeating: 0, count: re.count), im: [Float](repeating: 0, count: im.count))
			s.re.replaceSubrange(bins, with: re[bins])
			s.im.replaceSubrange(bins, with: im[bins])
			return s
		}
		/// Peaks at `d` when this sound is the other one `d` samples later.
		func correlated(with o: Spectrum) -> Spectrum {
			Spectrum(re: vDSP.add(vDSP.multiply(re, o.re), vDSP.multiply(im, o.im)),
			         im: vDSP.subtract(vDSP.multiply(im, o.re), vDSP.multiply(re, o.im)))
		}
		var energy: Float { 2 * (vDSP.sumOfSquares(re) + vDSP.sumOfSquares(im)) }
	}

	private let size: Int, log2n: vDSP_Length, setup: FFTSetup

	init(size: Int) {
		self.size = size
		log2n = vDSP_Length(size.trailingZeroBitCount)
		setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2))!
	}
	deinit { vDSP_destroy_fftsetup(setup) }

	func forward(_ a: [Float]) -> Spectrum {
		var s = Spectrum(re: [Float](repeating: 0, count: size / 2), im: [Float](repeating: 0, count: size / 2))
		s.re.withUnsafeMutableBufferPointer { re in s.im.withUnsafeMutableBufferPointer { im in
			var split = DSPSplitComplex(realp: re.baseAddress!, imagp: im.baseAddress!)
			a.withUnsafeBytes {
				vDSP_ctoz($0.bindMemory(to: DSPComplex.self).baseAddress!, 2, &split, 1, vDSP_Length(size / 2))
			}
			vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
		} }
		s.im[0] = 0
		return Spectrum(re: vDSP.multiply(0.5, s.re), im: vDSP.multiply(0.5, s.im))
	}

	func inverse(_ spectrum: Spectrum) -> [Float] {
		var s = spectrum
		var a = [Float](repeating: 0, count: size)
		s.re.withUnsafeMutableBufferPointer { re in s.im.withUnsafeMutableBufferPointer { im in
			var split = DSPSplitComplex(realp: re.baseAddress!, imagp: im.baseAddress!)
			vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(FFT_INVERSE))
			a.withUnsafeMutableBytes {
				vDSP_ztoc(&split, 1, $0.bindMemory(to: DSPComplex.self).baseAddress!, 2, vDSP_Length(size / 2))
			}
		} }
		return vDSP.multiply(1 / Float(size), a)
	}
}

/// Moves every frequency up by the same few hertz: two all-pass chains 90° apart
/// (coefficients by Olli Niemitalo), multiplied with a quadrature oscillator.
struct FrequencyShifter {
	private static let a: [Double] = [0.6923878, 0.9360654322959, 0.9882295226860, 0.9987488452737].map { $0 * $0 }
	private static let b: [Double] = [0.4021921162426, 0.8561710882420, 0.9722909545651, 0.9952884791278].map { $0 * $0 }
	private var za = [Double](repeating: 0, count: 16)
	private var zb = [Double](repeating: 0, count: 16)
	private var delayed = 0.0
	private var phase = 0.0
	private let step: Double

	init(hertz: Double, rate: Double) { step = 2 * .pi * hertz / rate }

	mutating func process(_ input: [Float]) -> [Float] {
		var out = [Float](repeating: 0, count: input.count)
		for i in 0..<input.count {
			let x = Double(input[i])
			let p = Self.chain(x, Self.a, &za)
			let q = Self.chain(x, Self.b, &zb)
			out[i] = Float(delayed * cos(phase) + q * sin(phase))
			delayed = p
			phase += step
			if phase > 2 * .pi { phase -= 2 * .pi }
		}
		return out
	}

	/// y[n] = c · (x[n] + y[n-2]) − x[n-2], four times in a row.
	private static func chain(_ x: Double, _ c: [Double], _ z: inout [Double]) -> Double {
		var v = x
		for s in 0..<4 {
			let o = s * 4
			let y = c[s] * (v + z[o + 3]) - z[o + 1]
			z[o + 1] = z[o]; z[o] = v
			z[o + 3] = z[o + 2]; z[o + 2] = y
			v = y
		}
		return v
	}
}
