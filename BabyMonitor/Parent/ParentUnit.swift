import AudioToolbox
import Network
import UIKit
import UserNotifications

/// The unit you carry: finds the child unit on the Wi-Fi, plays what it hears,
/// and raises an alarm when the child gets loud or the link goes quiet.
final class ParentUnit: ObservableObject {
	enum Link: Equatable { case searching, connecting, live, lost }
	enum Mode: String, CaseIterable { case always, onNoise }

	@Published private(set) var link = Link.searching
	@Published private(set) var children: [String] = []
	@Published private(set) var status: ChildStatus?
	@Published private(set) var level: Float = -90
	@Published private(set) var frame: UIImage?
	@Published private(set) var events: [Date] = []
	@Published private(set) var lostAlarm = false
	@Published private(set) var audibleUntil = Date.distantPast
	@Published private(set) var problem: String?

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
	@Published private(set) var target: String? { didSet { save(target, "target") } }

	/// Seconds without audio before the connection-lost alarm goes off. Short
	/// drops (Wi-Fi roaming, a restart of the child app) reconnect silently.
	let lostAfter: TimeInterval = 10
	/// How long the sound stays on in "only on noise" mode after the last loud moment.
	let openFor: TimeInterval = 15
	/// A noise event needs this many loud chunks (~85 ms each) within 1.5 s.
	let loudChunksForEvent = 3
	/// Quiet time that separates two noise events, so one long cry is one event.
	let quietBetweenEvents: TimeInterval = 30

	private let net = DispatchQueue(label: "babymonitor.parent.net")
	private let playback = Playback()
	private var browser: NWBrowser?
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

	init() {
		let d = UserDefaults.standard
		mode = Mode(rawValue: d.string(forKey: "parent.mode") ?? "") ?? .always
		gain = d.object(forKey: "parent.gain") as? Float ?? 2
		threshold = d.object(forKey: "parent.threshold") as? Float ?? -40
		rotation = d.integer(forKey: "parent.rotation")
		wantsVideo = d.bool(forKey: "parent.video")
		target = d.string(forKey: "parent.target")
	}

	private func save(_ value: Any?, _ key: String) {
		UserDefaults.standard.set(value, forKey: "parent." + key)
	}

	// MARK: lifecycle

	func start() {
		guard !running else { return }
		running = true
		UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
		do { try playback.start() } catch { problem = "Audio: \(error.localizedDescription)" }
		browse()
		timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.watchdog() }
		RunLoop.main.add(timer!, forMode: .common)
	}

	func stop() {
		running = false
		timer?.invalidate()
		browser?.cancel()
		browser = nil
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
		if !value { frame = nil }
		sendCommand()
	}

	func choose(_ name: String) {
		target = name
		disconnect()
		everLive = false
		link = .searching
		connectIfPossible()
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

		let silentFor = now.timeIntervalSince(lastAudio)
		if conn != nil && link == .live && silentFor > 4 {
			disconnect()   // stalled: the socket may look open, but nothing comes through
		}
		if conn != nil && lastAudio < connectStarted && now.timeIntervalSince(connectStarted) > 8 {
			disconnect()   // Bonjour resolution can hang without ever failing
		}
		if conn == nil && now >= retryAt { connectIfPossible() }

		if everLive && silentFor > lostAfter {
			if link != .lost { link = .lost }
			if !lostAlarm {
				lostAlarm = true
				alarmAcknowledged = false
				playback.setAlarm(true)
				notify("Connection lost", "No sound from \(status?.name ?? "the child unit") for \(Int(lostAfter)) seconds.")
			}
			if !alarmAcknowledged && now.timeIntervalSince(lastBuzz) > 3 {
				lastBuzz = now
				AudioServicesPlaySystemSound(kSystemSoundID_Vibrate)
			}
		}
	}

	// MARK: network

	private func browse() {
		let browser = NWBrowser(for: .bonjour(type: Wire.serviceType, domain: nil), using: NWParameters())
		browser.browseResultsChangedHandler = { [weak self] results, _ in
			let names = results.compactMap { result -> String? in
				if case .service(let name, _, _, _) = result.endpoint { return name }
				return nil
			}.sorted()
			DispatchQueue.main.async {
				self?.children = names
				if self?.conn == nil { self?.connectIfPossible() }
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
		if target == nil || (!children.isEmpty && !children.contains(target!) && !everLive) {
			target = children.first
		}
		guard let name = target else { return }

		let endpoint = NWEndpoint.service(name: name, type: Wire.serviceType, domain: "local.", interface: nil)
		let conn = NWConnection(to: endpoint, using: Wire.parameters())
		self.conn = conn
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
		conn?.cancel()
		conn = nil
		frame = nil
		if link == .live || link == .connecting { link = everLive ? .lost : .searching }
		retryAt = Date().addingTimeInterval(2)
	}

	private func sendCommand() {
		guard let conn = conn,
		      let body = try? JSONEncoder().encode(ParentCommand(wantsVideo: wantsVideo && foreground)) else { return }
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
				self.status = status
				if status.name != target { target = status.name }
			}
		case .command: break
		}
	}

	private func audio(_ samples: [Int16]) {
		let now = Date()
		lastAudio = now
		if link != .live {
			link = .live
			everLive = true
		}
		if lostAlarm {
			lostAlarm = false
			playback.setAlarm(false)
			notify("Connected again", "Sound from \(status?.name ?? "the child unit") is back.")
		}

		let db = PCM.level(samples)
		level = db
		let loud = db >= threshold
		if loud {
			lastLoud.append(now)
			audibleUntil = now.addingTimeInterval(openFor)
		}
		lastLoud.removeAll { now.timeIntervalSince($0) > 1.5 }
		if lastLoud.count >= loudChunksForEvent { noise(at: now) }

		let audible = mode == .always || now < audibleUntil
		playback.play(samples, gain: audible ? gain : 0)
	}

	private func noise(at now: Date) {
		defer { lastNoise = now }
		guard now.timeIntervalSince(lastNoise) > quietBetweenEvents else { return }
		events.insert(now, at: 0)
		if events.count > 100 { events.removeLast() }
		AudioServicesPlaySystemSound(kSystemSoundID_Vibrate)
		notify("Noise", "\(status?.name ?? "Child unit") is getting loud.")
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
