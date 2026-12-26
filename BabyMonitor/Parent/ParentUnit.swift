import AVFoundation
import AudioToolbox
import Network
import UIKit
import UserNotifications

/// The unit you carry: finds the child unit on the Wi-Fi, plays what it hears,
/// raises an alarm when the child gets loud or the link goes quiet, and sends
/// your voice to the child unit while you hold Talk.
final class ParentUnit: ObservableObject {
	enum Link: Equatable { case searching, connecting, live, lost }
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
	let lostAfter: TimeInterval = 10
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
	private var monitor: NWPathMonitor?
	private var firstSeen: [String: Date] = [:]
	private var failedAttempts = 0
	private var offlineSince = Date()
	private var conn: NWConnection?
	private var timer: Timer?
	private var running = false
	private var foreground = true
	private var everLive = false
	private var lastAudio = Date.distantPast
	private var lastLoud: [Date] = []
	private var lastNoise = Date.distantPast
	private var alarmAcknowledged = false
	private var lastBuzz = Date.distantPast
	private var retryAt = Date.distantPast
	private var connectStarted = Date.distantPast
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
		let monitor = NWPathMonitor(prohibitedInterfaceTypes: [.cellular, .loopback, .other])
		monitor.pathUpdateHandler = { [weak self] path in
			DispatchQueue.main.async { self?.onNetwork = path.status == .satisfied }
		}
		monitor.start(queue: net)
		self.monitor = monitor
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
		monitor?.cancel()
		monitor = nil
		disconnect()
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
		guard !wantsTalk, conn != nil, link == .live else { return }
		wantsTalk = true
		AVAudioSession.sharedInstance().requestRecordPermission { granted in
			DispatchQueue.main.async {
				// The first press shows the permission prompt; by the time it is answered
				// the button has usually been let go.
				guard self.wantsTalk, !self.talking, let conn = self.conn else { return }
				guard granted else {
					self.problem = "Microphone access is off. Turn it on in Settings > Moonwave to talk."
					return
				}
				self.playback.onChunk = { pcm in
					conn.send(content: Wire.frame(.talk, pcm), completion: .idempotent)
				}
				do {
					try self.playback.setCapture(true)
					self.talking = true
				} catch {
					self.playback.onChunk = nil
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
		playback.onChunk = nil
		try? playback.setCapture(false)   // back to playback only, so the mic indicator goes away
		talking = false
		talkEnded = Date()
	}

	/// nil picks whichever paired child unit is around.
	func choose(_ id: String?) {
		target = id
		disconnect()
		everLive = false
		status = nil
		lostAlarm = false
		playback.setAlarm(false)
		link = .searching
		stuck = false
		failedAttempts = 0
		offlineSince = Date()
		connectIfPossible()
	}

	// MARK: routes

	func setRoute(_ route: Route, _ on: Bool) { apply(routes.setting(route, on)) }

	private func apply(_ choice: RouteChoice) {
		routes = choice
		choice.save()
		sendCommand()
		guard running else { return }
		browser?.cancel()
		browse()
		guard let current = route, !choice.has(current) else { return }
		// The child unit has to hear about it first.
		DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
			guard let current = self.route, !self.routes.has(current) else { return }
			self.disconnect()
			self.retryAt = Date()
		}
	}

	/// How a route is doing, in words.
	func state(of route: Route) -> String {
		if link == .live && self.route == route { return "In use" }
		if !routes.has(route) { return "Off" }
		if found.contains(where: { $0.id == target && $0.routes.contains(route) }) {
			if link == .live { return "Ready" }
			return failedAttempts > 1 ? "\(childName) is there, but the connection fails. Guest Wi-Fi often blocks it." : "Found, connecting…"
		}
		switch route {
		case .wifi:
			if !onNetwork { return "This device isn't on a Wi-Fi." }
			return link == .live ? "Not found on this Wi-Fi" : "Not found on this Wi-Fi. Both units need the same one, and guest Wi-Fi often blocks this."
		case .direct:
			return link == .live ? "Not found" : "Not found. Both units need it on, Wi-Fi switched on and a few rooms between them at most."
		}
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
		if conn != nil && link == .live && silentFor > 4 {
			disconnect()   // stalled: the socket may look open, but nothing comes through
		}
		if conn != nil && lastAudio < connectStarted && now.timeIntervalSince(connectStarted) > 8 {
			disconnect()   // Bonjour resolution can hang without ever failing
		}
		if conn == nil && now >= retryAt { connectIfPossible() }
		let nowStuck = link != .live && now.timeIntervalSince(offlineSince) > stuckAfter
		if nowStuck != stuck { stuck = nowStuck }

		if everLive && silentFor > lostAfter {
			if link != .lost { link = .lost }
			if !lostAlarm {
				lostAlarm = true
				alarmAcknowledged = false
				if !demo { playback.setAlarm(true) }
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
				self.firstSeen = Dictionary(uniqueKeysWithValues: found.map { ($0.id, self.firstSeen[$0.id] ?? Date()) })
				if self.conn == nil { self.connectIfPossible() }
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

	private func connectIfPossible() {
		guard running, conn == nil else { return }
		// A key that doesn't match fails the TLS handshake, but the connection keeps retrying
		// instead of reporting it, so don't try.
		let here = found.filter { child in pairings.contains { $0.id == child.id && $0.check == child.check } }
		// Stick with the child unit from last time. Only when it hasn't shown up a few
		// seconds after launch, fall back to another paired one that is around.
		if target == nil || (!here.isEmpty && !here.contains { $0.id == target } && !everLive
		                     && Date().timeIntervalSince(startedAt) > 5) {
			target = here.first?.id
		}
		guard let child = here.first(where: { $0.id == target }), let key = current?.key else { return }
		let ways = routes.routes.filter(child.routes.contains)
		// The direct route is often found first. Give the better one a moment to show up.
		if ways == [.direct], routes.has(.wifi), Date().timeIntervalSince(firstSeen[child.id] ?? Date()) < 2 { return }
		// A Wi-Fi can show the child unit and still block the connection, so take turns.
		guard !ways.isEmpty else { return }
		let way = ways[failedAttempts % ways.count]

		let parameters = Wire.parameters(key: key)
		if way == .direct {
			parameters.includePeerToPeer = true
			// Otherwise the system takes the Wi-Fi whenever it can.
			parameters.requiredInterface = child.interfaces.first { Route($0) == .direct }
		}
		let conn = NWConnection(to: child.endpoint, using: parameters)
		self.conn = conn
		route = way
		if link != .lost { link = .connecting }
		retryAt = Date().addingTimeInterval(3)
		connectStarted = Date()

		conn.stateUpdateHandler = { [weak self] state in
			DispatchQueue.main.async {
				guard let self = self, self.conn === conn else { return }
				switch state {
				case .ready: self.sendCommand()
				case .waiting, .failed: self.disconnect()
				default: break
				}
			}
		}
		Wire.receive(on: conn, frame: { [weak self] kind, body in
			DispatchQueue.main.async {
				guard let self = self, self.conn === conn else { return }
				self.handle(kind, body)
			}
		}, closed: { [weak self] in
			DispatchQueue.main.async {
				guard let self = self, self.conn === conn else { return }
				self.disconnect()
			}
		})
		conn.start(queue: net)
	}

	private func disconnect() {
		stopTalking()
		if link == .live { offlineSince = Date() }
		if conn != nil && lastAudio < connectStarted { failedAttempts += 1 }
		conn?.cancel()
		conn = nil
		route = nil
		frame = nil
		askedVolume = nil
		volumeStuck = false
		if link == .live || link == .connecting { link = everLive ? .lost : .searching }
		retryAt = Date().addingTimeInterval(2)
	}

	private func sendCommand(volume: Float? = nil) {
		guard let conn = conn,
		      let body = try? JSONEncoder().encode(ParentCommand(wantsVideo: wantsVideo && foreground,
		                                                       volume: volume, routes: routes)) else { return }
		conn.send(content: Wire.frame(.command, body), completion: .idempotent)
	}

	// MARK: incoming

	private func handle(_ kind: Wire.Kind, _ body: Data) {
		switch kind {
		case .audio: audio(PCM.samples(body))
		case .video:
			if foreground && wantsVideo { frame = UIImage(data: body) }
		case .status:
			if let status = try? JSONDecoder().decode(ChildStatus.self, from: body) {
				if status.volume != self.status?.volume { volumeStuck = false }
				self.status = status
				if let theirs = status.routes, theirs.changed > routes.changed { apply(theirs) }
				if let i = pairings.firstIndex(where: { $0.id == target }), pairings[i].name != status.name {
					pairings[i].name = status.name
					savePairings()
				}
			}
		case .command, .talk: break
		}
	}

	private func audio(_ samples: [Int16]) {
		let now = Date()
		lastAudio = now
		if link != .live {
			link = .live
			everLive = true
			failedAttempts = 0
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
