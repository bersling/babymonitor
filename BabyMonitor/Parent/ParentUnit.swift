import AVFoundation
import AudioToolbox
import Network
import UIKit
import UserNotifications

/// The unit you carry: finds the child unit on the Wi-Fi, plays what it hears,
/// raises an alarm when the child gets loud or the link goes quiet, and sends
/// your voice to the child unit while you hold Talk.
final class ParentUnit: ObservableObject {
	/// `stopped`: someone ended child mode on the child unit, so the silence is no reason for an alarm.
	enum Link: Equatable { case searching, connecting, live, lost, stopped }
	enum Mode: String, CaseIterable { case always, onNoise }

	/// A child unit that is on the network right now.
	struct Found: Equatable {
		var id: String
		var name: String
		var check: String
		var endpoint: NWEndpoint
		var interfaces: Set<NWInterface>
		var routes: Set<Route> { Set(interfaces.map(Route.init)) }
	}

	@Published private(set) var link = Link.searching
	/// What the connection runs over.
	@Published private(set) var route: Route?
	@Published private(set) var routes = RouteChoice.load()
	/// Not connected for `stuckAfter`: time to say what was tried.
	@Published private(set) var stuck = false
	/// This device is on a Wi-Fi, or on a cable.
	@Published private(set) var onNetwork = true
	/// This device has internet, over whatever.
	@Published private(set) var online = true
	/// Child units in Bluetooth reach, and what's wrong with Bluetooth here.
	@Published private(set) var nearby: Set<String> = []
	@Published private(set) var bluetoothProblem: String?
	@Published private(set) var found: [Found] = []
	@Published private(set) var pairings: [PairingCode]
	@Published private(set) var status: ChildStatus?
	@Published private(set) var level: Float = -90
	@Published private(set) var frame: UIImage?
	@Published private(set) var events: [Date] = []
	@Published private(set) var lostAlarm = false
	@Published private(set) var audibleUntil = Date.distantPast
	@Published private(set) var problem: String?
	@Published private(set) var talking = false
	/// The child unit hears this one, so the sound is turned down to keep it from howling.
	@Published private(set) var tooClose = false
	/// The child unit's volume that you just set, until it had time to report back.
	@Published private(set) var askedVolume: Float?
	/// It reported back, and its volume isn't what you set.
	@Published private(set) var volumeStuck = false

	@Published var mode: Mode { didSet { save(mode.rawValue, "mode") } }
	@Published var gain: Float { didSet { save(gain, "gain") } }
	@Published var threshold: Float { didSet { save(threshold, "threshold") } }
	@Published var rotation: Int { didSet { save(rotation, "rotation") } }
	@Published var wantsVideo: Bool {
		didSet {
			save(wantsVideo, "video")
			if !wantsVideo { frame = nil }
			sendCommand()
		}
	}
	/// The id of the child unit to listen to.
	@Published private(set) var target: String? { didSet { save(target, "child") } }

	var current: PairingCode? { pairings.first { $0.id == target } }
	/// How loud your voice is on the child unit, 0...1. nil when it doesn't say, up to version 1.0.1.
	var childVolume: Float? { askedVolume ?? status?.volume }
	var childName: String { status?.name ?? current?.name ?? "the child unit" }
	/// Child units on the network that this unit isn't paired with.
	var strangers: [Found] { found.filter { child in !pairings.contains { $0.id == child.id } } }
	/// Paired child units on the network whose key has changed: they made a new code.
	var refused: Set<String> {
		Set(found.filter { child in pairings.contains { $0.id == child.id && $0.check != child.check } }.map(\.id))
	}

	/// Seconds without audio before the connection-lost alarm goes off. Short
	/// drops (Wi-Fi roaming, a restart of the child app) reconnect silently.
	/// Out and about on mobile data gaps are normal, so it takes longer, and it's a message without the siren.
	var lostAfter: TimeInterval { away ? 60 : 10 }
	private var away: Bool { lastRoute == .internet && !onNetwork }
	private var lastRoute: Route?
	let stuckAfter: TimeInterval = 15
	/// How long the sound stays on in "only on noise" mode after the last loud moment.
	let openFor: TimeInterval = 15
	/// A noise event needs this many loud chunks (~85 ms each) within 1.5 s.
	let loudChunksForEvent = 3
	/// Quiet time that separates two noise events, so one long cry is one event.
	let quietBetweenEvents: TimeInterval = 30
	/// After you let go of Talk, the child's microphone still hears the end of your
	/// voice through the speaker. Muted and ignored for this long.
	let talkTail: TimeInterval = 1.5
	/// Below this volume of the child unit a voice is easily missed there.
	static let quietVolume: Float = 0.25

	private let net = DispatchQueue(label: "babymonitor.parent.net")
	private let playback = AudioIO(capture: false, duckOthersWhenCapturing: true)
	private var wantsTalk = false
	private var talkEnded = Date.distantPast
	private var volumeAskedAt = Date.distantPast
	private var browser: NWBrowser?
	private var monitors: [NWPathMonitor] = []
	private var offlineSince = Date()
	private let chain = Chain()
	private lazy var bluetooth = BluetoothFinder(queue: net)
	private var decoder = Voice.Decoder()
	private var timer: Timer?
	private var running = false
	private var foreground = true
	private var everLive = false
	private var lastAudio = Date.distantPast
	private var lastLoud: [Date] = []
	private var lastNoise = Date.distantPast
	private var alarmAcknowledged = false
	private var lastBuzz = Date.distantPast
	private var startedAt = Date()
	#if DEBUG
	/// Store screenshots: `SIMCTL_CHILD_BABYPHONE_DEMO=1 xcrun simctl launch …` plays nothing, asks for
	/// nothing and lists a few noise events from last night.
	private let demo = ProcessInfo.processInfo.environment["BABYPHONE_DEMO"] != nil
	#else
	private let demo = false
	#endif

	init() {
		let d = UserDefaults.standard
		mode = Mode(rawValue: d.string(forKey: "parent.mode") ?? "") ?? .always
		gain = d.object(forKey: "parent.gain") as? Float ?? 2
		threshold = d.object(forKey: "parent.threshold") as? Float ?? -40
		rotation = d.integer(forKey: "parent.rotation")
		wantsVideo = d.bool(forKey: "parent.video")
		target = d.string(forKey: "parent.child")
		pairings = Vault.read("parent").flatMap { try? JSONDecoder().decode([PairingCode].self, from: $0) } ?? []
		chain.canTry = { [weak self] in self?.canTry($0) ?? false }
		chain.open = { [weak self] in self?.open($0) }
		chain.onReady = { [weak self] pipe in self?.sendCommand(on: pipe, trying: true) }
		chain.onFrame = { [weak self] in self?.handle($0, $1) }
		chain.onLive = { [weak self] in self?.switched(to: $0) }
	}

	private func save(_ value: Any?, _ key: String) {
		UserDefaults.standard.set(value, forKey: "parent." + key)
	}

	// MARK: lifecycle

	func start() {
		guard !running else { return }
		running = true
		startedAt = Date()
		offlineSince = Date()
		if demo {
			let today = Calendar.current.startOfDay(for: Date())
			let minutes: [Double] = [312, 227, -2]   // 5:12, 3:47, 23:58
			events = minutes.map { today.addingTimeInterval($0 * 60) }
		} else {
			UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
		}
		do { try playback.start() } catch { problem = "Audio: \(error.localizedDescription)" }
		browse()
		let local = NWPathMonitor(prohibitedInterfaceTypes: [.cellular, .loopback, .other]), any = NWPathMonitor()
		local.pathUpdateHandler = { [weak self] path in
			DispatchQueue.main.async { self?.onNetwork = path.status == .satisfied }
		}
		any.pathUpdateHandler = { [weak self] path in
			DispatchQueue.main.async {
				self?.online = path.status == .satisfied
				self?.connect()
			}
		}
		monitors = [local, any]
		monitors.forEach { $0.start(queue: net) }
		bluetooth.onChange = { [weak self] nearby, problem in
			guard let self = self else { return }
			self.nearby = nearby
			self.bluetoothProblem = problem
			self.connect()
		}
		#if DEBUG
		// Simulators can't scan: `SIMCTL_CHILD_BABYPHONE_PAIR=<code> xcrun simctl launch …`
		if let text = ProcessInfo.processInfo.environment["BABYPHONE_PAIR"], let code = PairingCode(text: text) { pair(code) }
		#endif
		timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.watchdog() }
		RunLoop.main.add(timer!, forMode: .common)
	}

	func stop() {
		running = false
		timer?.invalidate()
		browser?.cancel()
		browser = nil
		monitors.forEach { $0.cancel() }
		monitors = []
		bluetooth.run(false, keys: [:])
		stopTalking()
		chain.reset()
		playback.setAlarm(false)
		playback.stop()
		lostAlarm = false
		everLive = false
		link = .searching
	}

	/// Video is pointless with the screen off, so it pauses in the background.
	func setForeground(_ value: Bool) {
		foreground = value
		if !value {
			frame = nil
			stopTalking()
		}
		sendCommand()
	}

	// MARK: talk

	/// Half duplex, like a walkie-talkie: while you talk, the child's audio is muted
	/// here, or the child unit's speaker would echo back through this phone.
	func startTalking() {
		guard !wantsTalk, chain.pipe != nil, link == .live else { return }
		wantsTalk = true
		AVAudioSession.sharedInstance().requestRecordPermission { granted in
			DispatchQueue.main.async {
				// The first press shows the permission prompt; by the time it is answered
				// the button has usually been let go.
				guard self.wantsTalk, !self.talking, let pipe = self.chain.pipe else { return }
				guard granted else {
					self.problem = "Microphone access is off. Turn it on in Settings > Moonwave to talk."
					return
				}
				if pipe.route?.isFast == false {
					let encoder = Voice.Encoder()
					self.playback.onChunk = { pcm in pipe.send(.talkOpus, encoder.encode(pcm), droppable: true) }
				} else {
					self.playback.onChunk = { pcm in pipe.send(.talk, pcm) }
				}
				self.chain.hold = true   // no change of connection in the middle of a sentence
				do {
					try self.playback.setCapture(true)
					self.talking = true
				} catch {
					self.playback.onChunk = nil
					self.chain.hold = false
					self.problem = "Microphone: \(error.localizedDescription)"
					try? self.playback.setCapture(false)
				}
			}
		}
	}

	func setChildVolume(_ volume: Float) {
		guard link == .live else { return }
		askedVolume = volume
		volumeAskedAt = Date()
		volumeStuck = false
		sendCommand(volume: volume)
	}

	#if DEBUG
	/// `SIMCTL_CHILD_BABYPHONE_VOLUME_TEST=0.6 xcrun simctl launch …` sets the child unit's volume once,
	/// 15 s after connecting, for simulators, where nobody can drag the slider.
	private lazy var volumeTest = ProcessInfo.processInfo.environment["BABYPHONE_VOLUME_TEST"].flatMap(Float.init)

	private func runVolumeTestIfAsked() {
		guard let volume = volumeTest else { return }
		volumeTest = nil
		DispatchQueue.main.asyncAfter(deadline: .now() + 15) { self.setChildVolume(volume) }
	}

	/// `SIMCTL_CHILD_BABYPHONE_ROUTE_OFF_TEST=wifi xcrun simctl launch …` turns that route off 10 s after connecting.
	private lazy var routeOffTest = ProcessInfo.processInfo.environment["BABYPHONE_ROUTE_OFF_TEST"].flatMap(Route.init)

	private func runRouteOffTestIfAsked() {
		guard let route = routeOffTest else { return }
		routeOffTest = nil
		DispatchQueue.main.asyncAfter(deadline: .now() + 10) { self.setRoute(route, false) }
	}

	private var talkTestDone = false

	/// `SIMCTL_CHILD_BABYPHONE_TALK_TEST=1 xcrun simctl launch …` holds Talk for 4 s once
	/// connected, so the talk path can be checked on simulators, which can't press a button.
	private func runTalkTestIfAsked() {
		guard !talkTestDone, ProcessInfo.processInfo.environment["BABYPHONE_TALK_TEST"] != nil else { return }
		talkTestDone = true
		DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self.startTalking() }
		DispatchQueue.main.asyncAfter(deadline: .now() + 6) { self.stopTalking() }
	}
	#endif

	func stopTalking() {
		wantsTalk = false
		guard talking else { return }
		chain.hold = false
		playback.onChunk = nil
		try? playback.setCapture(false)   // back to playback only, so the mic indicator goes away
		talking = false
		talkEnded = Date()
	}

	/// nil picks whichever paired child unit is around.
	func choose(_ id: String?) {
		target = id
		stopTalking()
		chain.reset()
		everLive = false
		lastRoute = nil
		status = nil
		lostAlarm = false
		playback.setAlarm(false)
		link = .searching
		stuck = false
		offlineSince = Date()
		connect()
	}

	// MARK: routes

	func setRoute(_ route: Route, _ on: Bool) { apply(routes.setting(route, on)) }
	func setOrder(_ order: [Route]) { apply(routes.ordered(order)) }

	private func apply(_ choice: RouteChoice) {
		let before = routes
		routes = choice
		choice.save()
		// The child unit hears about it before this one leaves a route that's off now.
		sendCommand()
		guard running else { return }
		if before.has(.direct) != choice.has(.direct) {
			browser?.cancel()
			browse()
		}
		connect()
	}

	/// How a route is doing, in words.
	func state(of route: Route) -> String {
		if link == .live && self.route == route { return "In use" }
		if !routes.has(route) { return "Off" }
		let order = routes.routes, trouble = link == .live ? status?.trouble?[route.rawValue] : nil
		if link == .live, let used = self.route.flatMap(order.firstIndex), let own = order.firstIndex(of: route), own > used {
			return standby(route, trouble)
		}
		let failing = chain.failed(route)
		switch route {
		case .wifi, .direct:
			if finds(route) {
				return failing ? "\(childName) is there, but the connection fails. Guest Wi-Fi often blocks it." : "Found, connecting…"
			}
			if route == .direct { return "Not found. Both units need it on, Wi-Fi switched on and a few rooms between them at most." }
			if !onNetwork { return "This device isn't on a Wi-Fi." }
			return "Not found on this Wi-Fi. Both units need the same one, and guest Wi-Fi often blocks this."
		case .bluetooth:
			if let problem = bluetoothProblem { return problem }
			if let trouble = trouble { return "On the child unit: \(trouble)" }
			if finds(route) { return failing ? "\(childName) is there, but the connection fails." : "Found, connecting…" }
			return "Not found. Both units need it on and a room or two between them at most."
		case .internet:
			if !online { return "This device is offline." }
			if let missing = Relay.missing { return missing }
			switch chain.reasons[route] {
			case SocketCarrier.nobodyThere?: return "\(childName) isn't online. Moonwave has to be open there, with internet switched on."
			case let reason?: return reason
			case nil: return failing ? "No answer from \(childName)." : "Connecting…"
			}
		}
	}

	/// A better one is in use, so nobody tries this one. Say what's known.
	private func standby(_ route: Route, _ trouble: String?) -> String {
		switch route {
		case .wifi, .direct: return finds(route) ? "Ready" : "Not found right now"
		case .bluetooth: return bluetoothProblem ?? trouble.map { "On the child unit: \($0)" } ?? "On standby"
		case .internet: return !online ? "This device is offline." : Relay.missing ?? (trouble == nil ? "Ready" : "The child unit can't reach the relay.")
		}
	}

	private func finds(_ route: Route) -> Bool {
		route == .bluetooth ? target.map(nearby.contains) ?? false
			: found.contains { $0.id == target && $0.routes.contains(route) }
	}

	// MARK: pairing

	func pair(_ code: PairingCode) {
		var code = code
		if let theirs = code.routes, theirs.changed > routes.changed { apply(theirs) }
		code.routes = nil   // the choice is this unit's own, not one per child unit
		pairings.removeAll { $0.id == code.id }
		pairings.append(code)
		savePairings()
		choose(code.id)
	}

	func forget(_ id: String) {
		pairings.removeAll { $0.id == id }
		savePairings()
		if target == id { choose(nil) }
	}

	private func savePairings() {
		Vault.write(try? JSONEncoder().encode(pairings), "parent")
	}

	func acknowledgeAlarm() {
		alarmAcknowledged = true
		playback.setAlarm(false)
	}

	func clearEvents() { events.removeAll() }

	// MARK: watchdog

	private func watchdog() {
		guard running else { return }
		let now = Date()
		if !playback.isRunning { playback.restart() }
		if let asked = askedVolume, now.timeIntervalSince(volumeAskedAt) > 3 {
			volumeStuck = abs((status?.volume ?? asked) - asked) > 0.1
			askedVolume = nil
		}

		let silentFor = now.timeIntervalSince(lastAudio)
		connect()
		let nowStuck = link != .live && link != .stopped && now.timeIntervalSince(offlineSince) > stuckAfter
		if nowStuck != stuck { stuck = nowStuck }

		if everLive && link != .stopped && silentFor > lostAfter {
			if link != .lost { link = .lost }
			if !lostAlarm {
				lostAlarm = true
				alarmAcknowledged = false
				if !demo && !away { playback.setAlarm(true) }
				notify("Connection lost", "No sound from \(childName) for \(Int(lostAfter)) seconds.")
			}
			if !alarmAcknowledged && now.timeIntervalSince(lastBuzz) > 3 {
				lastBuzz = now
				AudioServicesPlaySystemSound(kSystemSoundID_Vibrate)
			}
		}
	}

	// MARK: network

	private func browse() {
		let parameters = NWParameters()
		parameters.includePeerToPeer = routes.has(.direct)
		let browser = NWBrowser(for: .bonjourWithTXTRecord(type: Wire.serviceType, domain: nil), using: parameters)
		browser.browseResultsChangedHandler = { [weak self] results, _ in
			var found: [Found] = []
			for result in results {
				guard case .service(let name, _, _, _) = result.endpoint, case .bonjour(let txt) = result.metadata,
				      let id = txt["id"], let check = txt["check"] else { continue }
				if let i = found.firstIndex(where: { $0.id == id }) {
					found[i].interfaces.formUnion(result.interfaces)
				} else {
					found.append(Found(id: id, name: name, check: check, endpoint: result.endpoint, interfaces: Set(result.interfaces)))
				}
			}
			found.sort { $0.name < $1.name }
			DispatchQueue.main.async {
				guard let self = self else { return }
				self.found = found
				self.connect()
			}
		}
		browser.stateUpdateHandler = { [weak self, weak browser] state in
			DispatchQueue.main.async {
				guard let self = self, let browser = browser, browser === self.browser else { return }
				switch state {
				case .ready:
					if self.problem?.hasPrefix("Network") == true { self.problem = nil }
				case .waiting(let error):
					self.problem = Wire.describe(error)
				case .failed(let error):
					self.problem = Wire.describe(error)
					browser.cancel()
					DispatchQueue.main.asyncAfter(deadline: .now() + 3) { if self.running { self.browse() } }
				default: break
				}
			}
		}
		self.browser = browser
		browser.start(queue: net)
	}

	/// Every second and whenever something changed. `chain` decides what to do.
	private func connect() {
		guard running else { return }
		Relay.look(routes.on.contains(Route.internet.rawValue), trouble: link != .live) { [weak self] in
			self?.objectWillChange.send()
			self?.connect()
		}
		// A key that doesn't match can't connect, so don't try.
		let here = found.filter { child in pairings.contains { $0.id == child.id && $0.check == child.check } }
		// Stick with the child unit from last time. Only when it hasn't shown up a few
		// seconds after launch, fall back to another paired one that is around.
		let around = here.map(\.id) + pairings.map(\.id).filter(nearby.contains)
		if target == nil || (!around.isEmpty && !around.contains(target!) && !everLive && !chain.isTrying
		                     && Date().timeIntervalSince(startedAt) > 5) {
			let next = around.first ?? (target == nil && pairings.count == 1 ? pairings[0].id : target)
			if next != target {
				target = next
				chain.reset()
			}
		}
		chain.order = current == nil ? [] : routes.routes
		// Looking costs battery, so only while nothing better is in use.
		let better = chain.route.map { chain.order.prefix(while: { $0 != .bluetooth }).contains($0) } ?? false
		bluetooth.run(routes.has(.bluetooth) && current != nil && !better && chain.route != .bluetooth,
		              keys: Dictionary(pairings.map { ($0.id, $0.key) }, uniquingKeysWith: { $1 }))
		chain.tick()
		if link != .live && link != .lost && link != .stopped {
			let now = chain.isTrying ? Link.connecting : .searching
			if link != now { link = now }
		}
	}

	private func canTry(_ route: Route) -> Bool {
		guard let code = current else { return false }
		switch route {
		case .wifi, .direct:
			return found.contains { $0.id == code.id && $0.check == code.check && $0.routes.contains(route) }
		case .bluetooth: return nearby.contains(code.id)
		case .internet: return online && Relay.room(code.key, .parent) != nil
		}
	}

	private func open(_ route: Route) -> Pipe? {
		guard let code = current else { return nil }
		switch route {
		case .wifi, .direct:
			guard let child = found.first(where: { $0.id == code.id }) else { return nil }
			let parameters = Wire.parameters(key: code.key)
			if route == .direct {
				parameters.includePeerToPeer = true
				// Otherwise the system takes the Wi-Fi whenever it can.
				parameters.requiredInterface = child.interfaces.first { Route($0) == .direct }
			}
			return NetworkPipe(NWConnection(to: child.endpoint, using: parameters), route: route, queue: net)
		case .bluetooth:
			return SealedPipe(bluetooth.call(code.id), side: .parent, key: code.key, route: route, queue: net)
		case .internet:
			return Relay.room(code.key, .parent).map {
				SealedPipe(SocketCarrier($0), side: .parent, key: code.key, route: route, queue: net)
			}
		}
	}

	/// The chain moved to another connection, or lost the last one.
	private func switched(to pipe: Pipe?) {
		route = pipe?.route
		frame = nil
		guard let pipe = pipe else {
			stopTalking()
			offlineSince = Date()
			askedVolume = nil
			volumeStuck = false
			if link == .live { link = everLive ? .lost : .searching }
			return
		}
		lastRoute = pipe.route
		decoder = Voice.Decoder()
		// The internet delivers less evenly.
		playback.cushion = pipe.route == .internet ? 0.5 : pipe.route == .bluetooth ? 0.3 : 0.2
		// Not more, or the echo of a unit in earshot comes back later than `FeedbackGuard` looks for it.
		playback.maxDelay = 1.1
		sendCommand()
	}

	private func sendCommand(volume: Float? = nil) {
		if let pipe = chain.pipe { sendCommand(on: pipe, volume: volume) }
	}

	private func sendCommand(on pipe: Pipe, volume: Float? = nil, trying: Bool = false) {
		let video = wantsVideo && foreground && !trying && pipe.route?.isFast != false
		guard let body = try? JSONEncoder().encode(ParentCommand(wantsVideo: video, volume: volume, routes: routes,
		                                                         trying: trying ? true : nil)) else { return }
		pipe.send(.command, body)
	}

	// MARK: incoming

	private func handle(_ kind: Wire.Kind, _ body: Data) {
		switch kind {
		case .audio: audio(PCM.samples(body))
		case .audioOpus: audio(decoder.decode(body))
		case .video:
			if foreground && wantsVideo { frame = UIImage(data: body) }
		case .status:
			if let status = try? JSONDecoder().decode(ChildStatus.self, from: body) {
				if status.stopped == true { childStopped(); return }
				if status.volume != self.status?.volume { volumeStuck = false }
				self.status = status
				if let theirs = status.routes, theirs.changed > routes.changed { apply(theirs) }
				if let i = pairings.firstIndex(where: { $0.id == target }), pairings[i].name != status.name {
					pairings[i].name = status.name
					savePairings()
				}
			}
		case .command, .talk, .talkOpus: break
		}
	}

	/// Said once and without the siren. From here on it keeps looking, and `audio` picks up when child mode starts again.
	private func childStopped() {
		lostAlarm = false
		playback.setAlarm(false)
		link = .stopped
		stuck = false
		chain.reset()   // nothing that was still on its way counts any more
		notify("\(childName) was stopped", "Child mode was ended there, so you won't hear anything until it's started again.")
	}

	private func audio(_ samples: [Int16]) {
		let now = Date()
		lastAudio = now
		if link != .live {
			link = .live
			everLive = true
			stuck = false
			#if DEBUG
			runTalkTestIfAsked()
			runVolumeTestIfAsked()
			runRouteOffTestIfAsked()
			#endif
		}
		if lostAlarm {
			lostAlarm = false
			playback.setAlarm(false)
			notify("Connected again", "Sound from \(childName) is back.")
		}

		let db = PCM.level(samples)
		level = db
		if talking || now.timeIntervalSince(talkEnded) < talkTail {
			playback.play(samples, gain: 0)   // keeps the timing, avoids the echo
			return
		}
		let loud = db >= threshold
		if loud {
			lastLoud.append(now)
			audibleUntil = now.addingTimeInterval(openFor)
		}
		lastLoud.removeAll { now.timeIntervalSince($0) > 1.5 }
		if lastLoud.count >= loudChunksForEvent { noise(at: now) }

		let audible = mode == .always || now < audibleUntil
		playback.play(samples, gain: audible && !demo ? gain : 0)
		let close = playback.safeGain < gain * (tooClose ? 0.9 : 0.5)
		if close != tooClose { tooClose = close }
	}

	private func noise(at now: Date) {
		defer { lastNoise = now }
		guard now.timeIntervalSince(lastNoise) > quietBetweenEvents else { return }
		events.insert(now, at: 0)
		if events.count > 100 { events.removeLast() }
		AudioServicesPlaySystemSound(kSystemSoundID_Vibrate)
		notify("Noise", "\(status?.name ?? current?.name ?? "The child unit") is getting loud.")
	}

	private func notify(_ title: String, _ body: String) {
		guard UIApplication.shared.applicationState != .active else { return }
		let content = UNMutableNotificationContent()
		content.title = title
		content.body = body
		content.sound = .default
		UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
	}
}
