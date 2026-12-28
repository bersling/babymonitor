import Foundation

/// Keeps a connection to one child unit over the best route that works. Main queue only.
///
/// Routes are tried in the chosen order. Each gets a short head start before the next one is tried as well,
/// and the first one that delivers sound is used. While a lower one is in use, the better ones are tried
/// again from time to time next to it, and the old connection only goes when the new one delivers sound.
final class Chain {
	/// Chosen routes, first choice first.
	var order: [Route] = [] { didSet { if order != oldValue { offOrder = nil } } }
	/// Whether there's any point in trying: the child unit was found there, or there's a way to look.
	var canTry: (Route) -> Bool = { _ in false }
	var open: (Route) -> Pipe? = { _ in nil }
	/// A new connection. The child unit needs to hear something before it sends sound.
	var onReady: (Pipe) -> Void = { _ in }
	/// Only from the connection in use.
	var onFrame: (Wire.Kind, Data) -> Void = { _, _ in }
	/// Another connection is in use now, or none.
	var onLive: (Pipe?) -> Void = { _ in }
	/// While this is on, nothing gets replaced.
	var hold = false

	private final class Attempt {
		let route: Route, pipe: Pipe, started: Date
		var adopted = Date.distantPast, heard = Date.distantPast
		/// The child unit says how it's doing right away, before there is any sound.
		var status: Data?
		init(_ route: Route, _ pipe: Pipe, _ now: Date) { self.route = route; self.pipe = pipe; started = now }
	}

	private var live: Attempt?
	private var attempts: [Route: Attempt] = [:]
	private var failures: [Route: Int] = [:]
	private var failedAt: [Route: Date] = [:]
	private var seen: Set<Route> = []
	private(set) var reasons: [Route: String] = [:]
	private var startedAt: Date
	/// Since when the route in use is switched off.
	private var offOrder: Date?
	private let clock: () -> Date
	private let later: (TimeInterval, @escaping () -> Void) -> Void

	/// Finding the child unit on a better route takes a moment after the start.
	static let discovery: TimeInterval = 2
	static let headStart: TimeInterval = 1.5
	static let attemptLimit: TimeInterval = 8
	/// Shorter than this in use counts as a failure, or the edge of the Wi-Fi's reach would make it jump back and forth.
	static let proven: TimeInterval = 60

	var route: Route? { live?.route }
	var pipe: Pipe? { live?.pipe }
	var isTrying: Bool { !attempts.isEmpty }
	func failed(_ route: Route) -> Bool { (failures[route] ?? 0) > 1 }

	init(clock: @escaping () -> Date = Date.init,
	     later: @escaping (TimeInterval, @escaping () -> Void) -> Void = { DispatchQueue.main.asyncAfter(deadline: .now() + $0, execute: $1) }) {
		self.clock = clock
		self.later = later
		startedAt = clock()
	}

	/// Drops everything and starts over, for another child unit.
	func reset() {
		let had = live != nil
		live?.pipe.cancel()
		attempts.values.forEach { $0.pipe.cancel() }
		live = nil
		attempts = [:]; failures = [:]; failedAt = [:]; reasons = [:]; seen = []
		startedAt = clock()
		if had { onLive(nil) }
	}

	private func rank(_ route: Route) -> Int { order.firstIndex(of: route) ?? order.count }
	/// The internet has gaps, a phone that changes cells for example.
	private func patience(_ route: Route) -> TimeInterval { route.isFast ? 4 : 8 }

	private func wait(_ route: Route) -> TimeInterval {
		let n = failures[route] ?? 0
		if n == 0 { return 0 }
		return live == nil ? 2 : min(300, 5 * pow(2, Double(min(n, 6))))
	}

	/// Call it every second and whenever something changed.
	func tick() {
		let now = clock()
		if let live = live, now.timeIntervalSince(live.heard) > patience(live.route) { drop(live) }
		for attempt in attempts.values where now.timeIntervalSince(attempt.started) > Self.attemptLimit { fail(attempt) }
		if let live = live, !order.contains(live.route) {
			// The others get a moment to take over without a gap.
			offOrder = offOrder ?? now
			if now.timeIntervalSince(offOrder!) > 5 { drop(live) }
		}

		let limit = live.map { rank($0.route) } ?? order.count
		for route in order.prefix(limit) {
			let possible = canTry(route)
			if possible && !seen.contains(route), let n = failures[route] { failures[route] = min(n, 1) }   // it's back
			if possible { seen.insert(route) } else { seen.remove(route) }
			if let attempt = attempts[route] {
				if live == nil && now.timeIntervalSince(attempt.started) < Self.headStart { return }
				continue
			}
			guard possible else {
				if live == nil && route != .internet && now.timeIntervalSince(startedAt) < Self.discovery {
					later(Self.discovery) { [weak self] in self?.tick() }
					return
				}
				continue
			}
			if let failed = failedAt[route], now.timeIntervalSince(failed) < wait(route) { continue }
			guard start(route, now) else { continue }
			if live == nil {
				later(Self.headStart) { [weak self] in self?.tick() }
				return
			}
		}
	}

	private func start(_ route: Route, _ now: Date) -> Bool {
		guard let pipe = open(route) else { return false }
		let attempt = Attempt(route, pipe, now)
		attempts[route] = attempt
		pipe.onReady = { [weak self, weak pipe] in
			DispatchQueue.main.async { if let self = self, let pipe = pipe { self.onReady(pipe) } }
		}
		pipe.onFrame = { [weak self, weak attempt] kind, body in
			DispatchQueue.main.async { if let self = self, let attempt = attempt { self.took(attempt, kind, body) } }
		}
		pipe.onClosed = { [weak self, weak attempt, weak pipe] in
			let reason = pipe?.reason
			DispatchQueue.main.async {
				guard let self = self, let attempt = attempt else { return }
				self.reasons[route] = reason
				if self.live === attempt { self.drop(attempt); self.tick() }
				else if self.attempts[route] === attempt { self.fail(attempt); self.tick() }
			}
		}
		pipe.start()
		return true
	}

	private func took(_ attempt: Attempt, _ kind: Wire.Kind, _ body: Data) {
		let sound = kind == .audio || kind == .audioOpus
		if sound { attempt.heard = clock() }
		if kind == .status && live !== attempt { attempt.status = body }
		if attempts[attempt.route] === attempt, sound, !hold { adopt(attempt) }
		if live === attempt { onFrame(kind, body) }
	}

	private func adopt(_ attempt: Attempt) {
		let old = live
		attempts[attempt.route] = nil
		if let old = old, rank(old.route) <= rank(attempt.route) { attempt.pipe.cancel(); return }
		attempt.adopted = clock()
		live = attempt
		reasons[attempt.route] = nil
		offOrder = nil
		for other in attempts.values where rank(other.route) > rank(attempt.route) {
			attempts[other.route] = nil
			other.pipe.cancel()
		}
		onLive(attempt.pipe)
		old?.pipe.cancel()
		if let status = attempt.status { onFrame(.status, status) }
	}

	private func fail(_ attempt: Attempt) {
		attempts[attempt.route] = nil
		failures[attempt.route, default: 0] += 1
		failedAt[attempt.route] = clock()
		attempt.pipe.cancel()
	}

	private func drop(_ attempt: Attempt) {
		live = nil
		offOrder = nil
		let now = clock()
		if now.timeIntervalSince(attempt.adopted) < Self.proven { failures[attempt.route, default: 0] += 1 } else { failures[attempt.route] = 0 }
		failedAt[attempt.route] = now
		attempt.pipe.cancel()
		onLive(nil)
	}
}
