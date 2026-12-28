import Foundation

setvbuf(stdout, nil, _IOLBF, 0)
var failed = 0
func check(_ what: String, _ ok: Bool, _ detail: @autoclosure () -> String = "") {
	print((ok ? "ok    " : "FAIL  ") + what + (ok ? "" : "  " + detail()))
	if !ok { failed += 1 }
}
/// Lets everything run that was queued.
func settle(_ seconds: TimeInterval = 0.02) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }

// MARK: the chain, with made-up connections and a clock that only moves when told to

final class FakePipe: Pipe {
	var cancelled = false
	init(_ route: Route) { super.init(route: route, queue: .main) }
	override func hangUp() { cancelled = true }
	func sound() { if !isReady { becomeReady(); onFrame(.status, Data()) }; onFrame(.audio, Data()) }
	func die() { finish() }
}

final class World {
	var now = Date(timeIntervalSince1970: 1_000_000)
	var possible: Set<Route> = []
	/// Routes where the child unit answers. The others stay silent.
	var works: Set<Route> = []
	var pipes: [FakePipe] = []
	var used: [Route?] = []
	var log: [(TimeInterval, Route)] = []
	private var timers: [(Date, () -> Void)] = []
	private(set) var gap: TimeInterval = 0
	var statuses = 0
	private var lastSound: Date?
	private(set) var chain: Chain!
	private let began: Date

	init(_ order: [Route], possible: Set<Route>, works: Set<Route>) {
		began = now
		self.possible = possible
		self.works = works
		chain = Chain(clock: { [unowned self] in self.now }, later: { [unowned self] in self.timers.append((self.now.addingTimeInterval($0), $1)) })
		chain.order = order
		chain.canTry = { [unowned self] in self.possible.contains($0) }
		chain.open = { [unowned self] route in
			self.log.append((self.now.timeIntervalSince(self.began), route))
			let pipe = FakePipe(route)
			self.pipes.append(pipe)
			return pipe
		}
		chain.onLive = { [unowned self] in self.used.append($0?.route) }
		chain.onFrame = { [unowned self] kind, _ in
			if kind == .status { self.statuses += 1; return }
			self.gap = max(self.gap, self.now.timeIntervalSince(self.lastSound ?? self.now))
			self.lastSound = self.now
		}
	}

	var tries: [Route] { log.map(\.1) }
	func open(_ route: Route) -> Int { pipes.filter { $0.route == route && !$0.cancelled }.count }

	func run(_ seconds: TimeInterval) {
		for i in 0..<Int((seconds * 10).rounded()) {
			now = now.addingTimeInterval(0.1)
			let due = timers.filter { $0.0 <= now }
			timers.removeAll { $0.0 <= now }
			due.forEach { $0.1() }
			// A new connection takes 0.3 s until there is sound.
			for pipe in pipes where !pipe.cancelled && works.contains(pipe.route!) {
				if let i = pipes.firstIndex(where: { $0 === pipe }), now.timeIntervalSince(began) - log[i].0 >= 0.3 { pipe.sound() }
			}
			settle(0.0005)
			if i % 10 == 9 { chain.tick(); settle(0.0005) }
		}
	}
}

let all: [Route] = [.wifi, .direct, .bluetooth, .internet]
do {
	let w = World(all, possible: Set(all), works: Set(all))
	w.run(30)
	check("everything works: Wi-Fi, and nothing else is opened", w.used == [.wifi] && w.tries == [.wifi], "\(w.used) \(w.log)")
}
do {
	let w = World(all, possible: [.wifi, .internet], works: [.internet])
	w.run(10)
	check("Wi-Fi shows the child unit but blocks: internet within 3.5 s", w.used == [.internet] && (w.log.first { $0.1 == .internet }?.0 ?? 99) < 3.2, "\(w.used) \(w.log)")
	w.run(590)
	let retries = w.tries.filter { $0 == .wifi }.count
	check("the blocked Wi-Fi is tried again, less and less often", (3...8).contains(retries) && w.used == [.internet], "\(retries) \(w.used)")
	w.works.insert(.wifi)
	w.run(330)
	check("and used once it works, without a gap", w.used == [.internet, .wifi] && w.open(.internet) == 0 && w.gap < 4, "\(w.used) gap \(w.gap)")
}
do {
	let w = World(all, possible: [.internet], works: Set(all))
	w.run(8)
	check("away from home: internet, after giving the others 2 s", w.used == [.internet] && w.log[0].0 >= 2 && w.log[0].0 < 3.2, "\(w.used) \(w.log)")
	w.possible.insert(.wifi)
	w.run(5)
	check("back home: Wi-Fi takes over", w.used == [.internet, .wifi], "\(w.used)")
	check("the status sent before the first sound arrives, once per connection", w.statuses == 2, "\(w.statuses)")
}
do {
	let w = World(all, possible: [.wifi, .internet], works: Set(all))
	w.run(120)
	w.works.remove(.wifi)   // out of the door; the Wi-Fi list is still the old one
	w.run(20)
	check("Wi-Fi goes silent: internet before the 10 s alarm", w.used == [.wifi, nil, .internet] && w.gap < 9, "\(w.used) gap \(w.gap)")
}
do {
	let w = World(all, possible: [.wifi], works: [.wifi])
	w.run(120)
	w.pipes.last!.die()
	w.run(3)
	check("the only connection breaks: back within 2 s", w.used == [.wifi, nil, .wifi] && w.gap < 2, "\(w.used) gap \(w.gap)")
}
do {
	let w = World([.internet, .bluetooth, .wifi], possible: Set(all), works: Set(all))
	w.run(10)
	check("a changed order counts: internet first", w.used == [.internet] && w.tries == [.internet], "\(w.log)")
	w.chain.order = [.bluetooth, .internet, .wifi]
	w.run(5)
	check("and changing it moves the connection over", w.used == [.internet, .bluetooth] && w.gap < 1, "\(w.used) gap \(w.gap)")
}
do {
	let w = World([.wifi, .internet], possible: Set(all), works: Set(all))
	w.run(10)
	w.chain.order = [.internet]
	w.run(5)
	check("the one in use is switched off: the next takes over without a gap", w.used == [.wifi, .internet] && w.gap < 1 && w.open(.wifi) == 0, "\(w.used) gap \(w.gap)")
}
do {
	let w = World([.wifi, .bluetooth], possible: [.wifi], works: [.wifi])
	w.run(10)
	w.chain.order = [.bluetooth]
	w.run(8)
	check("switched off and nothing else works: it still ends", w.used == [.wifi, nil] && w.open(.wifi) == 0, "\(w.used)")
}
do {
	let w = World(all, possible: [.internet], works: Set(all))
	w.run(8)
	w.chain.hold = true
	w.possible.insert(.wifi)
	w.run(4)
	let during = w.used
	w.chain.hold = false
	w.run(2)
	check("no change while you talk, but right after", during == [.internet] && w.used == [.internet, .wifi], "\(during) \(w.used)")
}
do {
	let w = World([.wifi, .internet], possible: [.wifi, .internet], works: Set(all))
	for _ in 0..<60 {   // at the edge of the Wi-Fi: 5 s fine, 5 s nothing
		w.works.insert(.wifi); w.run(5)
		w.works.remove(.wifi); w.run(5)
	}
	let changes = w.used.count
	check("at the edge of the Wi-Fi it settles on the internet", changes < 25 && w.used.last == .internet && w.gap < 9, "\(changes) changes, gap \(w.gap)")
}
do {
	let w = World(all, possible: Set(all), works: [])
	w.run(60)
	check("nothing works: all four are tried, at most one connection each", Set(w.tries) == Set(all) && all.allSatisfy { w.open($0) <= 1 } && w.used.isEmpty, "\(w.log.count)")
	w.chain.reset()
	settle()
	check("reset closes everything", all.allSatisfy { w.open($0) == 0 })
}

// MARK: encryption

/// Two carriers that hand each other messages, with someone in between.
final class Wireless: Carrier {
	var onOpen: () -> Void = {}, onMessage: (Data) -> Void = { _ in }, onClosed: (String?) -> Void = { _ in }
	weak var other: Wireless?
	var tamper: (Int, Data) -> [Data] = { [$1] }
	var seen: [Data] = []
	var closed = false
	func start(on queue: DispatchQueue) { queue.async { self.onOpen() } }
	func send(_ message: Data) {
		seen.append(message)
		for m in tamper(seen.count - 1, message) { DispatchQueue.main.async { if let o = self.other, !o.closed { o.onMessage(m) } } }
	}
	func close() { closed = true; DispatchQueue.main.async { if let o = self.other, !o.closed { o.closed = true; o.onClosed(nil) } } }
}

final class Pair {
	let a = Wireless(), b = Wireless()   // a: parent unit, b: child unit
	let parent: SealedPipe, child: SealedPipe
	var atParent: [(Wire.Kind, Data)] = [], atChild: [(Wire.Kind, Data)] = []
	var parentReady = false, childReady = false, parentClosed = false, childClosed = false
	init(_ parentKey: Data, _ childKey: Data) {
		a.other = b; b.other = a
		parent = SealedPipe(a, side: .parent, key: parentKey, route: .internet, queue: .main)
		child = SealedPipe(b, side: .child, key: childKey, route: .internet, queue: .main)
		parent.onReady = { [unowned self] in parentReady = true; parent.send(.command, Data("command".utf8)) }
		child.onReady = { [unowned self] in childReady = true }
		parent.onFrame = { [unowned self] in atParent.append(($0, $1)) }
		child.onFrame = { [unowned self] in atChild.append(($0, $1)) }
		parent.onClosed = { [unowned self] in parentClosed = true }
		child.onClosed = { [unowned self] in childClosed = true }
	}
	func start() { child.start(); parent.start(); settle() }
}

let key = Data((0..<32).map { UInt8($0) }), otherKey = Data(repeating: 9, count: 32)
do {
	let p = Pair(key, key)
	p.start()
	for i in 0..<200 { p.child.send(.audioOpus, Data("sound \(i)".utf8), droppable: true); if i % 20 == 0 { settle(0.002) } }
	p.parent.send(.talkOpus, Data("voice".utf8))
	settle()
	check("both units get everything in order", p.atParent.count == 200 && p.atParent.last?.1 == Data("sound 199".utf8) && p.atChild.map(\.1) == [Data("command".utf8), Data("voice".utf8)], "\(p.atParent.count) \(p.atChild.count)")
	let wire = (p.a.seen + p.b.seen).reduce(Data(), +)
	check("nothing readable on the way", wire.range(of: Data("sound".utf8)) == nil && wire.range(of: Data("command".utf8)) == nil && wire.range(of: key) == nil)
	let q = Pair(key, key)
	q.start()
	check("another connection, other keys", q.a.seen[1] != p.a.seen[1])
	q.child.cancel(); settle()
	check("closing one side closes the other", q.parentClosed)

	let replay = Wireless(), victim = SealedPipe(replay, side: .child, key: key, route: .internet, queue: .main)
	var ready = false, closed = false, frames = 0
	victim.onReady = { ready = true }; victim.onClosed = { closed = true }; victim.onFrame = { _, _ in frames += 1 }
	victim.start(); settle()
	for m in p.a.seen where !closed { replay.onMessage(m) }
	settle()
	check("a recorded parent unit played again gets nothing", !ready && frames == 0 && closed)
}
do {
	let p = Pair(otherKey, key)
	p.start()
	check("wrong key: no connection, and no sound", !p.parentReady && !p.childReady && p.childClosed && p.atParent.isEmpty)
}
for (what, tamper) in [("changed", { i, m in i == 3 ? [m.dropLast() + [m.last! ^ 1]] : [m] }),
                       ("left out", { i, m in i == 3 ? [] : [m] }), ("repeated", { i, m in i == 3 ? [m, m] : [m] })] as [(String, (Int, Data) -> [Data])] {
	let p = Pair(key, key)
	p.b.tamper = tamper
	p.start()
	for i in 0..<10 { p.child.send(.audioOpus, Data("\(i)".utf8)) }
	settle()
	check("a message \(what) on the way ends the connection", p.parentClosed && p.atParent.count < 10, "\(p.atParent.count)")
}
do {
	let p = Pair(key, key)
	p.start()
	p.b.tamper = { _, _ in [] }   // the network swallows it for now
	let before = p.b.seen.reduce(0) { $0 + $1.count }
	for _ in 0..<500 { p.child.send(.audioOpus, Data(count: 250), droppable: true) }
	p.child.send(.status, Data(count: 100))
	settle()
	let sent = p.b.seen.reduce(0) { $0 + $1.count } - before
	check("a stuck network never collects more than a few seconds of sound", sent < 10_000 && p.b.seen.last!.count == 117, "\(sent)")
}
do {
	let p = Pair(key, key)
	p.start()
	for _ in 0..<50 { p.child.send(.audioOpus, Data(count: 400), droppable: true); settle(0.05) }   // 8 kB a second, real sound has 3
	check("the sound goes on after the first few seconds", p.atParent.count == 50, "\(p.atParent.count) of 50")
	// A phone that changes cells: nothing for a while, then everything at once.
	var held: [Data] = []
	p.b.tamper = { held.append($1); return [] }
	for _ in 0..<100 { p.child.send(.audioOpus, Data(count: 250), droppable: true) }
	settle()
	p.b.tamper = { [$1] }
	held.forEach(p.a.onMessage)
	for _ in 0..<20 { p.child.send(.audioOpus, Data(count: 250), droppable: true); settle(0.05) }
	let before = p.atParent.count
	for _ in 0..<20 { p.child.send(.audioOpus, Data(count: 250), droppable: true); settle(0.05) }
	check("and after a gap in the network", p.atParent.count == before + 20, "\(p.atParent.count - before) of 20")
}
do {
	// The way a Bluetooth channel looks: two pairs of streams with small buffers.
	var in1: InputStream?, out1: OutputStream?, in2: InputStream?, out2: OutputStream?
	Stream.getBoundStreams(withBufferSize: 512, inputStream: &in1, outputStream: &out1)
	Stream.getBoundStreams(withBufferSize: 512, inputStream: &in2, outputStream: &out2)
	let queue = DispatchQueue(label: "net")
	let parent = SealedPipe(StreamCarrier(in1!, out2!, owner: nil), side: .parent, key: key, route: .bluetooth, queue: queue)
	let child = SealedPipe(StreamCarrier(in2!, out1!, owner: nil), side: .child, key: key, route: .bluetooth, queue: queue)
	var got: [Data] = [], closed = false
	parent.onReady = { parent.send(.command, Data([1])) }
	child.onReady = { for i in 0..<20 { child.send(.status, Data(repeating: UInt8(i), count: 700)) } }
	parent.onFrame = { got.append($1) }
	parent.onClosed = { closed = true }
	child.start(); parent.start()
	settle(0.5)
	check("over streams, as with Bluetooth", got.count == 20 && got.last == Data(repeating: 19, count: 700), "\(got.count)")
	child.cancel()
	settle(0.3)
	check("and the end of the stream closes it", closed)
}

do {
	// Nothing listens there, so this is what an unreachable relay looks like.
	let queue = DispatchQueue(label: "relay")
	let pipe = SealedPipe(SocketCarrier(URL(string: "ws://127.0.0.1:9/v1/x/parent")!), side: .parent, key: key, route: .internet, queue: queue)
	var reason: String??, began = Date()
	pipe.onClosed = { [unowned pipe] in reason = pipe.reason }
	pipe.start()
	while reason == nil && Date().timeIntervalSince(began) < 9 { settle(0.05) }
	check("an unreachable relay is named as the reason, quickly", reason == "The relay can't be reached." && Date().timeIntervalSince(began) < 7, "\(String(describing: reason)) after \(Date().timeIntervalSince(began))")
}

// MARK: sound

do {
	let encoder = Voice.Encoder(), decoder = Voice.Decoder()
	var bytes = 0, sent: [Int16] = [], got: [Int16] = []
	for chunk in 0..<60 {
		let part = (0..<1365).map { i -> Int16 in
			let t = Double(chunk * 1365 + i) / 16000
			return Int16(8000 * sin(2 * .pi * 440 * t) * (0.5 + 0.5 * sin(2 * .pi * 3 * t)))
		}
		sent += part
		let payload = encoder.encode(part.withUnsafeBytes { Data($0) })
		bytes += payload.count
		if chunk != 30 { got += decoder.decode(payload) }   // one is lost
	}
	let rate = Double(bytes) * 8 / (Double(sent.count) / 16000) / 1000
	check("compressed sound: about 21 kbit/s, same loudness, survives a lost piece", rate < 30 && abs(PCM.level(sent) - PCM.level(got)) < 1 && got.count > sent.count * 9 / 10,
	      "\(rate) kbit/s, \(PCM.level(sent)) \(PCM.level(got)), \(got.count) of \(sent.count)")
	check("a broken payload does no harm", decoder.decode(Data([0xff, 0xff, 1, 2])).isEmpty && decoder.decode(Data([0])).isEmpty)
	let quiet = Voice.Encoder(), listener = Voice.Decoder()
	let silence = (0..<60).map { _ in quiet.encode(Data(count: 2730)) }, heard = silence.map(listener.decode)
	check("silence is sent too, it's the sign of life", silence.allSatisfy { !$0.isEmpty } && heard.allSatisfy { !$0.isEmpty && PCM.level($0) < -60 },
	      "\(silence.map(\.count)) \(heard.map { "\($0.count):\(PCM.level($0))" })")
}

// MARK: the choice

do {
	Route.relayKnown = true
	let fresh = RouteChoice()
	check("Wi-Fi and internet are on at first", fresh.routes == [.wifi, .internet])
	check("Bluetooth comes second", fresh.all == [.wifi, .bluetooth, .direct, .internet], fresh.text)
	let old = RouteChoice(text: "wifi,direct,bluetooth,internet", changed: 5)
	check("an order someone chose stays", old.all == [.wifi, .direct, .bluetooth, .internet], old.text)
	let moved = fresh.setting(.bluetooth, true).ordered([.internet, .bluetooth, .wifi, .direct])
	check("the order counts", moved.routes == [.internet, .bluetooth, .wifi] && moved.changed > fresh.changed)
	var code = PairingCode.random(name: "Tom & Ida")
	check("an unchanged choice isn't in the code", !code.text.contains("&c="))
	code.routes = moved
	check("the code carries order and switches", PairingCode(text: code.text) == code, code.text)
	let future = RouteChoice(text: "wifi,-satellite,internet", changed: 5)
	check("a route from the future keeps its place", future.setting(.direct, true).ordered([.internet, .wifi, .direct, .bluetooth]).text == "internet,-satellite,wifi,direct,-bluetooth",
	      future.setting(.direct, true).ordered([.internet, .wifi, .direct, .bluetooth]).text)
	check("never empty", fresh.setting(.wifi, false).setting(.internet, false).routes == [.wifi])
	Route.relayKnown = false
	check("no relay, no internet route", fresh.routes == [.wifi] && !fresh.all.contains(.internet))
	check("it comes back with the relay", { Route.relayKnown = true; return fresh.setting(.direct, true).routes == [.wifi, .direct, .internet] }())
	let card = Bluetooth.card(key, 0x1234)
	let found = Bluetooth.read(card, ["x": otherKey, "a": key])
	check("a Bluetooth card is recognised with the right key only", found?.id == "a" && found?.psm == 0x1234 && Bluetooth.read(card, ["x": otherKey]) == nil && Bluetooth.card(key, 0x1234) != card)
}
print(failed == 0 ? "all ok" : "\(failed) FAILED")
exit(failed == 0 ? 0 : 1)
