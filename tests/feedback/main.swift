import AVFoundation
import Accelerate

// Simulates the loop between two units: sound in the room + echo of the other unit's speaker
// -> microphone -> Wi-Fi and playback delay -> FeedbackGuard -> speaker -> room.
//
//   [SEED=2] tests/feedback/run.sh [--long] [recording.wav ...]
//
// `--long` only tests the units apart, with 20 minutes of crying instead of one. Recordings are tested like the built-in sounds.

struct Random: RandomNumberGenerator {
	var s: UInt64
	mutating func next() -> UInt64 { s ^= s << 13; s ^= s >> 7; s ^= s << 17; return s }
}
/// `SEED=2` gives other random sounds and rooms.
var rng = Random(s: 88172645463325252 ^ (UInt64(ProcessInfo.processInfo.environment["SEED"] ?? "0")! << 20))
func noise() -> Float {
	let u = Float.random(in: 1e-7..<1, using: &rng), v = Float.random(in: 0..<1, using: &rng)
	return (-2 * log(u)).squareRoot() * cos(2 * .pi * v)
}
let rate = 16_000, chunk = 1365

func db(_ a: ArraySlice<Float>) -> Float {
	10 * log10(a.reduce(0) { $0 + $1 * $1 } / Float(max(1, a.count)) + 1e-12)
}
func scaled(_ a: [Float], to level: Float) -> [Float] {
	let g = pow(10, (level - db(a[...])) / 20)
	return a.map { $0 * g }
}

// MARK: sources

func cry(_ seconds: Int) -> [Float] {
	var out = [Float](repeating: 0, count: seconds * rate)
	var t = rate / 2
	while t < out.count {
		let length = Int(Float.random(in: 0.5...1.4, using: &rng) * Float(rate))
		let f0 = Float.random(in: 350...550, using: &rng), bend = Float.random(in: 0.1...0.4, using: &rng)
		let vibrato = Float.random(in: 4...8, using: &rng)
		var phase: Float = 0
		for i in 0..<length where t + i < out.count {
			let p = Float(i) / Float(length)
			let f = f0 * (1 + bend * sin(.pi * p)) * (1 + 0.02 * sin(2 * .pi * vibrato * Float(i) / Float(rate)))
			phase += 2 * .pi * f / Float(rate)
			var v: Float = 0
			for h in 1...12 where f * Float(h) < 7500 {
				let formant = exp(-pow((f * Float(h) - 1200) / 900, 2)) + 0.6 * exp(-pow((f * Float(h) - 3500) / 900, 2)) + 0.05
				v += formant * sin(phase * Float(h))
			}
			out[t + i] = (v + 0.15 * noise()) * min(1, min(p, 1 - p) * 10)
		}
		t += length + Int(Float.random(in: 0.2...0.7, using: &rng) * Float(rate))
	}
	return out
}
func hum(_ seconds: Int) -> [Float] {
	(0..<seconds * rate).map { i in
		let t = Float(i) / Float(rate)
		return sin(2 * .pi * 200 * t) + 0.5 * sin(2 * .pi * 400 * t) + 0.3 * sin(2 * .pi * 1200 * t) + 0.2 * sin(2 * .pi * 3150 * t)
	}
}
/// A music box: the same eight notes over and over, one every 0.25 s.
func melody(_ seconds: Int) -> [Float] {
	let notes: [Float] = [523, 659, 784, 1047, 784, 659, 523, 392]
	return (0..<seconds * rate).map { i in
		let p = i % (rate / 4), f = notes[(i / (rate / 4)) % 8], t = Float(p) / Float(rate)
		return exp(-t * 9) * (sin(2 * .pi * f * t) + 0.4 * sin(2 * .pi * 3 * f * t) + 0.2 * sin(2 * .pi * 5 * f * t))
	}
}
/// A drum loop: identical clicks and noise bursts, two per second.
func beat(_ seconds: Int) -> [Float] {
	let hit = (0..<3000).map { exp(-Float($0) / 500) * noise() }
	return (0..<seconds * rate).map { i in let p = i % (rate / 2); return p < hit.count ? hit[p] : 0 }
}
/// A heartbeat from a sleep app: two identical soft thumps, 70 a minute.
func heartbeat(_ seconds: Int) -> [Float] {
	let thump = (0..<2400).map { i -> Float in let t = Float(i) / Float(rate); return exp(-t * 30) * (sin(2 * .pi * 90 * t) + 0.4 * sin(2 * .pi * 260 * t)) }
	return (0..<seconds * rate).map { i in
		let p = i % 13_714
		return (p < thump.count ? thump[p] : 0) + (p >= 4800 && p - 4800 < thump.count ? 0.7 * thump[p - 4800] : 0)
	}
}
func white(_ seconds: Int) -> [Float] { (0..<seconds * rate).map { _ in noise() } }
func silence(_ seconds: Int) -> [Float] { [Float](repeating: 0, count: seconds * rate) }

func load(_ path: String) -> [Float]? {
	guard let file = try? AVAudioFile(forReading: URL(fileURLWithPath: path)),
	      let input = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)),
	      (try? file.read(into: input)) != nil,
	      let format = AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: 1),
	      let converter = AVAudioConverter(from: file.processingFormat, to: format),
	      let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(Double(file.length) * Double(rate) / file.fileFormat.sampleRate) + 1024)
	else { return nil }
	var fed = false
	converter.convert(to: out, error: nil) { _, status in
		if fed { status.pointee = .endOfStream; return nil }
		fed = true; status.pointee = .haveData; return input
	}
	return Array(UnsafeBufferPointer(start: out.floatChannelData![0], count: Int(out.frameLength)))
}

// MARK: the loop

/// The way from speaker to microphone: a direct hit plus a decaying room tail.
func room(loop: Float, gain: Float, direct: Float) -> [Float] {
	var h = [Float](repeating: 0, count: 3200)
	h[20] = 0.64; h[21] = 0.64; h[19] = -0.21; h[22] = -0.21   // halfway between two samples
	let tail = scaled((0..<3200).map { $0 < 60 ? 0 : noise() * exp(-Float($0) / 900) }, to: 0)
	let energy = tail.reduce(0) { $0 + $1 * $1 }
	let ratio = pow(10, -direct / 10)
	for i in 60..<3200 { h[i] += tail[i] * (ratio / energy).squareRoot() }
	// `loop` is the broadband loop gain in dB at volume `gain`
	let total = h.reduce(0) { $0 + $1 * $1 }.squareRoot()
	let g = pow(10, loop / 20) / gain / total
	return h.map { $0 * g }
}

struct Result { var mic: [Float]; var limits: [Float] }

func simulate(_ source: [Float], room h: [Float]?, gain: Float, delay: Int = 6400, ambient: Float = -60,
              jitter: Bool = false, with g: FeedbackGuard = FeedbackGuard()) -> Result {
	var echo = [Float](repeating: 0, count: source.count + 64_000)
	var mic = [Float](repeating: 0, count: source.count)
	var r = Result(mic: [], limits: [])
	let hiss = pow(10, ambient / 20)
	var at = 0, d = delay
	while at + chunk <= source.count {
		for i in at..<at + chunk { mic[i] = max(-1, min(1, source[i] + echo[i] + hiss * noise())) }
		let pcm = mic[at..<at + chunk].map { Int16($0 * 32767) }
		if jitter && Int.random(in: 0..<60, using: &rng) == 0 { d = Int.random(in: 4000...12_000, using: &rng) }
		let out = g.process(pcm, gain: gain)
		if let h = h {
			var padded = [Float](repeating: 0, count: chunk + h.count - 1 + h.count - 1)
			for i in 0..<chunk { padded[h.count - 1 + i] = out[i] }
			var wet = [Float](repeating: 0, count: chunk + h.count - 1)
			h.withUnsafeBufferPointer { p in
				vDSP_conv(padded, 1, p.baseAddress! + h.count - 1, -1, &wet, 1, vDSP_Length(wet.count), vDSP_Length(h.count))
			}
			for i in 0..<wet.count where at + d + i < echo.count { echo[at + d + i] += wet[i] }
		}
		r.limits.append(min(gain, g.limit) / gain)
		at += chunk
	}
	r.mic = Array(mic[0..<at])
	return r
}

/// Walking up to the child unit with the parent unit in hand: from 8 m away to 0.5 m at `speed` m/s, then
/// standing there. The echo gets louder and its delay shrinks the whole way.
func walk(_ source: [Float], gain: Float, speed: Float, loopAtHalfMetre: Float) -> Result {
	let g = FeedbackGuard()
	var echo = [Float](repeating: 0, count: source.count + 64_000)
	var r = Result(mic: [], limits: [])
	var at = 0
	let k = pow(10, loopAtHalfMetre / 20) / gain * 0.5
	while at + chunk <= source.count {
		let mic = (at..<at + chunk).map { max(-1, min(1, source[$0] + echo[$0] + 0.001 * noise())) }
		let pcm = mic.map { Int16($0 * 32767) }
		let out = g.process(pcm, gain: gain)
		for i in 0..<chunk {
			let distance = max(0.5, 8 - speed * Float(at + i) / Float(rate))
			let delay = 6400 + distance / 343 * Float(rate), whole = Int(delay), part = delay - Float(whole)
			echo[at + i + whole] += out[i] * k / distance * (1 - part)
			echo[at + i + whole + 1] += out[i] * k / distance * part
		}
		r.mic += mic
		r.limits.append(min(gain, g.limit) / gain)
		at += chunk
	}
	return r
}

// MARK: checks

setvbuf(stdout, nil, _IONBF, 0)
func quantile(_ a: [Float], _ q: Float) -> Float { let s = a.sorted(); return s[min(s.count - 1, Int(q * Float(s.count)))] }
func loudest(_ a: [Float]) -> Float { stride(from: 0, to: a.count - 8000, by: 8000).map { db(a[$0..<$0 + 8000]) }.max()! }
var failures = 0
func check(_ ok: Bool, _ name: String, _ text: String) {
	if !ok { failures += 1 }
	print(ok ? "  ok  " : "  FAIL", name.padding(toLength: 18, withPad: " ", startingAt: 0), text)
}
func f(_ x: Float) -> String { String(format: "%.1f", x) }

var sources: [(String, [Float])] = [
	("cry", scaled(cry(CommandLine.arguments.contains("--long") ? 1200 : 60), to: -25)),
	("hum", scaled(hum(60), to: -35)), ("melody", scaled(melody(60), to: -30)), ("beat", scaled(beat(60), to: -30)),
	("heartbeat", scaled(heartbeat(60), to: -35)), ("white noise", scaled(white(60), to: -40)), ("silence", silence(60)),
]
for path in CommandLine.arguments.dropFirst() where !path.hasPrefix("-") {
	guard let a = load(path) else { print("can't read", path); exit(2) }
	sources.append(((path as NSString).lastPathComponent, scaled(a, to: -28)))
}

print("Apart: the sound must not get quieter")
for (name, s) in sources {
	for gain in [Float(2), 12] {
		let r = simulate(s, room: nil, gain: gain)
		let share = 100 * Float(r.limits.filter { $0 < 0.7 }.count) / Float(r.limits.count)
		check(share < 0.5 && r.limits.min()! > 0.3, "\(name) \(Int(gain))x", "lowest \(f(100 * r.limits.min()!)) % of the volume, under 70 % for \(f(share)) % of the time")
	}
}

if CommandLine.arguments.contains("--long") { print(failures == 0 ? "all ok" : "\(failures) failed"); exit(failures == 0 ? 0 : 1) }

// The loop gain is what one round adds at full volume. Above 0 dB it howls without the guard.
for (loop, direct) in [(Float(-6), Float(6)), (3, 6), (12, 10), (12, 0), (20, 10)] {
	print("Close, loop gain \(Int(loop)) dB, direct sound \(Int(direct)) dB over the echo of the room")
	for (name, s) in sources.map({ ($0.0, Array($0.1.prefix(60 * rate))) }) {
		for gain in [Float(2), 12] {   // exact loops right next to the units may swell a little
			let clean = simulate(s, room: nil, gain: gain)
			let r = simulate(s, room: room(loop: loop, gain: gain, direct: direct), gain: gain, jitter: true)
			let skip = 3 * rate
			let extra = db(r.mic[skip...]) - db(clean.mic[skip...])
			check(extra < (["beat", "melody"].contains(name) ? 12 : 6), "\(name) \(Int(gain))x", "\(f(extra)) dB louder than the room itself, volume at \(f(100 * quantile(r.limits, 0.5))) %")
		}
	}
}

for speed in [Float(0.5), 1, 1.5] {
	print("Walking in at \(speed) m/s, loop gain 12 dB at 0.5 m")
	for (name, s) in sources {
		let sound = Array(s.prefix(25 * rate))
		let r = walk(sound, gain: 2, speed: speed, loopAtHalfMetre: 12)
		let room = max(-60, loudest(sound)), peak = loudest(r.mic)
		check(peak < max(room + 6, -18), name, "loudest half second \(f(peak)) dB, the room itself \(f(room)) dB")
	}
}

print("Leaving the room: the volume must come back")
for (name, s) in sources {
	let g = FeedbackGuard()
	_ = simulate(Array(s.prefix(20 * rate)), room: room(loop: 12, gain: 2, direct: 6), gain: 2, with: g)
	let before = g.limit / 2
	let r = simulate(s + s, room: nil, gain: 2, with: g)
	let seconds = Float(r.limits.firstIndex { $0 > 0.9 } ?? 100_000) * Float(chunk) / Float(rate)
	check(seconds < 60, name, "from \(f(100 * before)) % to 90 % in \(f(seconds)) s")
}

print(failures == 0 ? "all ok" : "\(failures) failed")
exit(failures == 0 ? 0 : 1)
