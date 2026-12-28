import CryptoKit
import Foundation
import Network

/// One connection between the two units, whatever it runs over. Everything happens on `queue`.
class Pipe {
	/// Known from the start, or for an incoming connection once it's ready.
	fileprivate(set) var route: Route?
	/// The other side is there and has the pairing key.
	var onReady: () -> Void = {}
	var onFrame: (Wire.Kind, Data) -> Void = { _, _ in }
	/// Failed or closed, by either side. Called once.
	var onClosed: () -> Void = {}
	/// Why it failed, when the other end said so.
	fileprivate(set) var reason: String?
	fileprivate let queue: DispatchQueue
	fileprivate(set) var isReady = false
	private var closed = false

	init(route: Route?, queue: DispatchQueue) {
		self.route = route
		self.queue = queue
	}

	func start() {}
	/// Droppable frames are left out when the other side can't keep up, so a slow link never builds up delay.
	func send(_ kind: Wire.Kind, _ body: Data, droppable: Bool = false) {}
	func cancel() { queue.async { self.finish() } }
	func hangUp() {}

	func becomeReady() {
		guard !isReady, !closed else { return }
		isReady = true
		onReady()
	}

	func finish() {
		guard !closed else { return }
		closed = true
		isReady = false
		hangUp()
		onClosed()
		onReady = {}; onFrame = { _, _ in }; onClosed = {}
	}
}

/// Wi-Fi and direct Wi-Fi: TLS with the pairing key.
final class NetworkPipe: Pipe {
	private let conn: NWConnection
	private var inFlight = 0

	init(_ conn: NWConnection, route: Route? = nil, queue: DispatchQueue) {
		self.conn = conn
		super.init(route: route, queue: queue)
	}

	override func start() {
		conn.stateUpdateHandler = { [weak self] state in
			guard let self = self else { return }
			switch state {
			case .ready:
				if self.route == nil { self.route = Route(self.conn.currentPath) ?? .wifi }
				self.becomeReady()
			case .waiting, .failed, .cancelled: self.finish()
			default: break
			}
		}
		Wire.receive(on: conn, frame: { [weak self] in self?.onFrame($0, $1) }, closed: { [weak self] in self?.finish() })
		conn.start(queue: queue)
	}

	override func send(_ kind: Wire.Kind, _ body: Data, droppable: Bool = false) {
		queue.async {
			guard self.isReady, !(droppable && self.inFlight > 200_000) else { return }
			let frame = Wire.frame(kind, body)
			self.inFlight += frame.count
			self.conn.send(content: frame, completion: .contentProcessed { [weak self] _ in self?.inFlight -= frame.count })
		}
	}

	override func hangUp() { conn.cancel() }
}

/// Moves whole messages, in order, and knows nothing about what's in them.
protocol Carrier: AnyObject {
	var onOpen: () -> Void { get set }
	var onMessage: (Data) -> Void { get set }
	var onClosed: (String?) -> Void { get set }
	func start(on queue: DispatchQueue)
	func send(_ message: Data)
	func close()
}

/// Bluetooth and the internet: these don't come with TLS that ends at the other unit, so the frames are
/// encrypted here. A relay sees sizes and times, nothing else.
///
/// Both sides send a fresh Curve25519 key, authenticated with the pairing key. The session keys come from
/// both, one per direction: nobody without the pairing key gets in, and someone who gets hold of it later
/// can't decrypt what was said before. Every message is sealed with a counter as nonce, so one that is
/// changed, repeated, left out or reordered on the way ends the connection.
final class SealedPipe: Pipe {
	enum Side: String { case child, parent }

	/// Something came in. It isn't proven yet that the other side has the key.
	var onKnock: () -> Void = {}
	private let carrier: Carrier
	private let side: Side
	private let key: SymmetricKey
	private let mine = Curve25519.KeyAgreement.PrivateKey()
	private var sealing: SymmetricKey?
	private var opening: SymmetricKey?
	private var sealedCount: UInt64 = 0
	private var openedCount: UInt64 = 0

	/// Neither end can see how much is stuck on the way, so each says how much has arrived.
	private var sent = 0, arrived = 0, received = 0
	private var reportDue = false
	private var lastHeard = DispatchTime.now()
	/// About three seconds of compressed sound.
	private let window = 9_000
	private static let version: UInt8 = 1
	private static let report: UInt8 = 0
	static let maxMessage = 60_000

	init(_ carrier: Carrier, side: Side, key: Data, route: Route, queue: DispatchQueue) {
		self.carrier = carrier
		self.side = side
		self.key = SymmetricKey(data: key)
		super.init(route: route, queue: queue)
	}

	override func start() {
		carrier.onOpen = { [weak self] in
			guard let self = self, self.side == .parent else { return }
			self.carrier.send(self.hello(after: Data()))
		}
		carrier.onMessage = { [weak self] in self?.took($0) }
		carrier.onClosed = { [weak self] reason in
			self?.reason = reason
			self?.finish()
		}
		carrier.start(on: queue)
	}

	override func hangUp() {
		onKnock = {}
		carrier.close()
	}

	override func send(_ kind: Wire.Kind, _ body: Data, droppable: Bool = false) {
		queue.async {
			guard self.isReady else { return }
			if DispatchTime.now() > self.lastHeard + 15 { self.finish(); return }   // the other side is gone
			if droppable && self.sent - self.arrived > self.window { return }
			self.seal(kind.rawValue, body)
		}
	}

	// MARK: handshake

	private func proof(_ side: Side, _ keys: Data) -> Data {
		Data(HMAC<SHA256>.authenticationCode(for: Data("moonwave hello \(side.rawValue)".utf8) + [Self.version] + keys, using: key))
	}

	private func hello(after theirs: Data) -> Data {
		let own = mine.publicKey.rawRepresentation
		return [Self.version] + own + proof(side, theirs + own)
	}

	private func shake(_ message: Data) -> Bool {
		let own = mine.publicKey.rawRepresentation
		guard message.count == 65, message.first == Self.version else { return false }
		let theirs = Data(message.dropFirst().prefix(32)), mac = Data(message.suffix(32))
		let other: Side = side == .child ? .parent : .child
		let signed = Data("moonwave hello \(other.rawValue)".utf8) + [Self.version] + (side == .child ? theirs : own + theirs)
		guard HMAC<SHA256>.isValidAuthenticationCode(mac, authenticating: signed, using: key),
		      let theirKey = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: theirs),
		      let secret = try? mine.sharedSecretFromKeyAgreement(with: theirKey) else { return false }
		let both = side == .child ? theirs + own : own + theirs
		let salt = key.withUnsafeBytes { Data($0) }
		let derive = { (from: Side) in
			secret.hkdfDerivedSymmetricKey(using: SHA256.self, salt: salt, sharedInfo: Data("moonwave from \(from.rawValue)".utf8) + both,
			                               outputByteCount: 32)
		}
		sealing = derive(side)
		opening = derive(other)
		return true
	}

	// MARK: messages

	private static func nonce(_ count: UInt64) -> ChaChaPoly.Nonce {
		let bytes = Data(count: 4) + withUnsafeBytes(of: count.littleEndian) { Data($0) }
		return try! ChaChaPoly.Nonce(data: bytes)   // 12 bytes are always valid
	}

	private func seal(_ kind: UInt8, _ body: Data) {
		guard let sealing = sealing, body.count < Self.maxMessage,
		      let box = try? ChaChaPoly.seal(Data([kind]) + body, using: sealing, nonce: Self.nonce(sealedCount)) else { return }
		sealedCount += 1
		let message = box.ciphertext + box.tag
		if kind != Self.report { sent += message.count }
		carrier.send(message)
	}

	private func reportArrived() {
		reportDue = false
		guard isReady else { return }
		let n = UInt32(truncatingIfNeeded: received)
		seal(Self.report, Data([UInt8(n >> 24), UInt8(n >> 16 & 0xff), UInt8(n >> 8 & 0xff), UInt8(n & 0xff)]))
	}

	private func took(_ message: Data) {
		lastHeard = .now()
		guard let opening = opening else {
			guard shake(message) else { finish(); return }
			if side == .child {
				onKnock()
				carrier.send(hello(after: Data(message.dropFirst().prefix(32))))
			} else {
				becomeReady()
			}
			return
		}
		guard message.count >= 17,
		      let box = try? ChaChaPoly.SealedBox(nonce: Self.nonce(openedCount), ciphertext: message.dropLast(16), tag: message.suffix(16)),
		      let plain = try? ChaChaPoly.open(box, using: opening), let kind = plain.first else { finish(); return }
		openedCount += 1
		// A recorded hello gets this far, a sealed message only from someone who has the key.
		if !isReady { becomeReady() }
		let body = Data(plain.dropFirst())
		if kind == Self.report {
			if body.count == 4 { arrived = body.reduce(0) { $0 << 8 | Int($1) } }
			return
		}
		received += message.count
		if !reportDue {
			// Afterwards and not right away, so that the last message of a burst counts too: with its window full,
			// the other side sends nothing more that could bring on another report.
			reportDue = true
			queue.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.reportArrived() }
		}
		if let kind = Wire.Kind(rawValue: kind) { onFrame(kind, body) }
	}
}

/// Messages over a pair of streams, which is what a Bluetooth channel is: length (2 bytes, big endian), then
/// the message.
final class StreamCarrier: NSObject, Carrier, StreamDelegate {
	var onOpen: () -> Void = {}
	var onMessage: (Data) -> Void = { _ in }
	var onClosed: (String?) -> Void = { _ in }
	private let input: InputStream
	private let output: OutputStream
	/// The channel ends when nobody holds on to it.
	private var owner: AnyObject?
	private var queue = DispatchQueue.main
	// Everything below on the main queue: the streams run on the main run loop.
	private var incoming = Data()
	private var outgoing = Data()
	private var openStreams = 0
	private var closed = false

	init(_ input: InputStream, _ output: OutputStream, owner: AnyObject?) {
		self.input = input
		self.output = output
		self.owner = owner
	}

	func start(on queue: DispatchQueue) {
		self.queue = queue
		DispatchQueue.main.async {
			guard !self.closed else { return }
			for stream in [self.input, self.output] as [Stream] {
				stream.delegate = self
				stream.schedule(in: .main, forMode: .common)
				stream.open()
			}
		}
	}

	func send(_ message: Data) {
		guard message.count <= 0xffff else { return }
		DispatchQueue.main.async {
			guard !self.closed else { return }
			self.outgoing.append(contentsOf: [UInt8(message.count >> 8), UInt8(message.count & 0xff)])
			self.outgoing.append(message)
			self.flush()
		}
	}

	func close() { DispatchQueue.main.async { self.shut() } }

	private func shut() {
		guard !closed else { return }
		closed = true
		for stream in [input, output] as [Stream] {
			stream.delegate = nil
			stream.remove(from: .main, forMode: .common)
			stream.close()
		}
		owner = nil
	}

	private func flush() {
		while !closed, !outgoing.isEmpty, output.hasSpaceAvailable {
			let n = outgoing.withUnsafeBytes { output.write($0.bindMemory(to: UInt8.self).baseAddress!, maxLength: $0.count) }
			guard n > 0 else { return }
			outgoing = Data(outgoing.dropFirst(n))
		}
	}

	private func fill() {
		var chunk = [UInt8](repeating: 0, count: 4096)
		while !closed, input.hasBytesAvailable {
			let n = input.read(&chunk, maxLength: chunk.count)
			guard n > 0 else { break }
			incoming.append(contentsOf: chunk[0..<n])
		}
		while incoming.count >= 2 {
			let head = [UInt8](incoming.prefix(2)), length = Int(head[0]) << 8 | Int(head[1])
			guard incoming.count >= 2 + length else { return }
			let message = Data(incoming.dropFirst(2).prefix(length))
			incoming = Data(incoming.dropFirst(2 + length))
			queue.async { self.onMessage(message) }
		}
	}

	func stream(_ stream: Stream, handle event: Stream.Event) {
		switch event {
		case .openCompleted:
			openStreams += 1
			if openStreams == 2 { queue.async { self.onOpen() } }
		case .hasBytesAvailable: fill()
		case .hasSpaceAvailable: flush()
		case .errorOccurred, .endEncountered:
			guard !closed else { return }
			fill()
			shut()
			queue.async { self.onClosed(nil) }
		default: break
		}
	}
}

/// Messages over a WebSocket to the relay.
final class SocketCarrier: Carrier {
	var onOpen: () -> Void = {}
	var onMessage: (Data) -> Void = { _ in }
	var onClosed: (String?) -> Void = { _ in }
	private let conn: NWConnection
	private var queue: DispatchQueue?
	private var closed = false
	private var pongs = true
	private var opened = false
	private static let unreachable = "The relay can't be reached."
	/// What the relay's close code for "no child unit is waiting" turns into.
	static let nobodyThere = "Nobody there"
	private static let nobodyCode: UInt16 = 4404

	init(_ url: URL) {
		let tcp = NWProtocolTCP.Options()
		tcp.noDelay = true
		tcp.connectionTimeout = 6
		let parameters = NWParameters(tls: url.scheme == "ws" ? nil : NWProtocolTLS.Options(), tcp: tcp)
		let socket = NWProtocolWebSocket.Options()
		socket.autoReplyPing = true
		socket.maximumMessageSize = 1 << 16
		parameters.defaultProtocolStack.applicationProtocols.insert(socket, at: 0)
		conn = NWConnection(to: .url(url), using: parameters)
	}

	func start(on queue: DispatchQueue) {
		self.queue = queue
		conn.stateUpdateHandler = { [weak self] state in
			switch state {
			case .ready:
				self?.opened = true
				self?.onOpen()
				self?.keepAlive()
			case .waiting, .failed: self?.end(Self.unreachable)
			default: break
			}
		}
		receive()
		conn.start(queue: queue)
	}

	func send(_ message: Data) {
		let context = NWConnection.ContentContext(identifier: "message", metadata: [NWProtocolWebSocket.Metadata(opcode: .binary)])
		conn.send(content: message, contentContext: context, isComplete: true, completion: .idempotent)
	}

	func close() {
		closed = true
		conn.cancel()
	}

	private func end(_ reason: String?) {
		guard !closed else { return }
		close()
		onClosed(reason ?? (opened ? nil : Self.unreachable))
	}

	private func receive() {
		conn.receiveMessage { [weak self] content, context, _, error in
			guard let self = self, !self.closed else { return }
			let socket = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
			if socket?.opcode == .close {
				if case .privateCode(Self.nobodyCode)? = socket?.closeCode { self.end(Self.nobodyThere) } else { self.end(nil) }
				return
			}
			guard error == nil else { self.end(nil); return }
			if socket?.opcode == .binary, let content = content { self.onMessage(content) }
			self.receive()
		}
	}

	/// The child unit waits here for hours. This keeps the way open and notices when it isn't any more.
	private func keepAlive() {
		queue?.asyncAfter(deadline: .now() + 20) { [weak self] in
			guard let self = self, let queue = self.queue, !self.closed else { return }
			guard self.pongs else { self.end(Self.unreachable); return }
			self.pongs = false
			let ping = NWProtocolWebSocket.Metadata(opcode: .ping)
			ping.setPongHandler(queue) { [weak self] error in if error == nil { self?.pongs = true } }
			self.conn.send(content: Data(), contentContext: .init(identifier: "ping", metadata: [ping]), isComplete: true, completion: .idempotent)
			self.keepAlive()
		}
	}
}
