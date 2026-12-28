import CryptoKit
import Foundation

/// The internet route: both units connect out to a relay, which joins them and passes on sealed messages.
/// See `relay/` for the program itself.
enum Relay {
	/// Names the relay, so that it can move without an app update.
	private static let directory: URL = {
		#if DEBUG
		if let text = testFile, let url = URL(string: text) { return url }
		#endif
		return URL(string: "https://raw.githubusercontent.com/bersling/babymonitor/main/relay.json")!
	}()
	#if DEBUG
	/// Another place for relay.json, looked at every 5 s.
	private static let testFile = ProcessInfo.processInfo.environment["BABYPHONE_RELAY_FILE"]
	#endif
	private struct Entry: Decodable { var url: String? }

	private(set) static var base: URL? = {
		#if DEBUG
		if let text = ProcessInfo.processInfo.environment["BABYPHONE_RELAY"] { return URL(string: text) }
		#endif
		return UserDefaults.standard.string(forKey: "relay").flatMap(address)
	}()
	private static var lastLook = Date.distantPast
	private static var lookFailed = false
	private static var looked = false
	/// Of whoever asked last: a unit may stop and another one start while a look is under way.
	private static var changed: () -> Void = {}

	private static func address(_ text: String) -> URL? {
		guard let url = URL(string: text), url.scheme == "wss", url.host != nil else { return nil }
		return url
	}

	/// Main queue. Looks up where the relay is and calls `changed` if it moved: every ten minutes, or every two
	/// when that may be what's wrong (`trouble`). With the internet route off it asks nobody.
	static func look(_ on: Bool, trouble: Bool, changed: @escaping () -> Void) {
		guard on else { return }
		Self.changed = changed
		#if DEBUG
		if ProcessInfo.processInfo.environment["BABYPHONE_RELAY"] != nil { return }
		#endif
		var wait: TimeInterval = trouble || lookFailed ? 120 : 600
		#if DEBUG
		if testFile != nil { wait = 5 }
		#endif
		guard Date().timeIntervalSince(lastLook) > wait else { return }
		lastLook = Date()
		let request = URLRequest(url: directory, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
		URLSession.shared.dataTask(with: request) { data, response, _ in
			let entry = (response as? HTTPURLResponse)?.statusCode == 200
				? data.flatMap { try? JSONDecoder().decode(Entry.self, from: $0) } : nil
			DispatchQueue.main.async {
				lookFailed = entry == nil
				guard let entry = entry else { return }
				looked = true
				let found = entry.url.flatMap(address)
				guard found != base else { return }
				UserDefaults.standard.set(found?.absoluteString, forKey: "relay")
				base = found
				Self.changed()
			}
		}.resume()
	}

	/// Why there's no address, if there is none.
	static var missing: String? {
		if base != nil { return nil }
		return lookFailed ? "Can't look up the relay. Is this device online?" : looked ? "There's no relay at the moment." : "Looking up the relay…"
	}

	/// The two units meet in a room. Its name comes from the pairing key, so only they know it, and it
	/// says nothing about them.
	static func room(_ key: Data, _ side: SealedPipe.Side) -> URL? {
		let mac = HMAC<SHA256>.authenticationCode(for: Data("moonwave relay room".utf8), using: SymmetricKey(data: key))
		let name = mac.prefix(16).map { String(format: "%02x", $0) }.joined()
		return base?.appendingPathComponent("v1/\(name)/\(side.rawValue)")
	}
}

/// The child unit's end: one quiet connection waits at the relay. When a parent unit knocks, that one becomes
/// the connection with it, and the next one starts waiting.
final class RelayHost {
	enum State: Equatable { case off, connecting, waiting, unreachable }

	/// On `queue`.
	var onPipe: (SealedPipe) -> Void = { _ in }
	/// On the main queue.
	var onState: (State) -> Void = { _ in }
	private let queue: DispatchQueue
	private var key: Data?
	private var waiting: SealedPipe?
	private var failures = 0

	init(queue: DispatchQueue) { self.queue = queue }

	/// nil turns it off.
	func run(key: Data?) {
		queue.async {
			self.key = key
			self.failures = 0
			let old = self.waiting
			self.waiting = nil
			old?.cancel()
			self.report(key == nil ? .off : .connecting)
			self.wait()
		}
	}

	private func report(_ state: State) { DispatchQueue.main.async { self.onState(state) } }

	private func wait() {
		guard let key = key, waiting == nil, let url = Relay.room(key, .child) else { return }
		let carrier = SocketCarrier(url)
		let pipe = SealedPipe(carrier, side: .child, key: key, route: .internet, queue: queue)
		waiting = pipe
		pipe.onKnock = { [weak self, weak pipe] in
			guard let self = self, let pipe = pipe, self.waiting === pipe else { return }
			self.waiting = nil
			self.onPipe(pipe)
			self.wait()
		}
		pipe.onClosed = { [weak self, weak pipe] in
			guard let self = self, self.waiting === pipe else { return }
			self.waiting = nil
			self.failures += 1
			self.report(.unreachable)
			self.queue.asyncAfter(deadline: .now() + min(60, pow(2, Double(self.failures)))) { self.wait() }
		}
		pipe.start()
		let opened = carrier.onOpen
		carrier.onOpen = { [weak self, weak pipe] in
			opened()
			guard let self = self, self.waiting === pipe else { return }
			self.failures = 0
			self.report(.waiting)
		}
	}
}
