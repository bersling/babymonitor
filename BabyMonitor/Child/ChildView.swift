import SwiftUI
import UniformTypeIdentifiers

/// Mostly black, so it doesn't light up the room. Dims itself after 30 seconds;
/// a tap wakes it. Leaving needs a long press, so a toddler can't end it by accident.
struct ChildView: View {
	@StateObject private var unit = ChildUnit()
	@Binding var role: Role?
	@State private var dimmed = false
	@State private var lastTouch = Date()
	@State private var brightness = UIScreen.main.brightness
	@State private var editingName = ""
	@State private var nightLight = UserDefaults.standard.bool(forKey: "child.nightLight")
	/// Shows by itself until the first parent unit has connected.
	@State private var showPairing = !UserDefaults.standard.bool(forKey: "child.paired")
	@State private var showConnections = ConnectionsView.openAtLaunch
	@State private var shownParents = 0
	private let tick = Timer.publish(every: 5, on: .main, in: .common).autoconnect()

	var body: some View {
		ZStack {
			(nightLight ? Color(red: 0.35, green: 0.17, blue: 0.05) : Color.black).ignoresSafeArea()
			SystemVolumeHost(volume: unit.systemVolume)
			if !dimmed { controls }
		}
		.contentShape(Rectangle())
		.onTapGesture { wake() }
		.onAppear {
			unit.start()
			editingName = unit.name
			lastTouch = Date()
			#if DEBUG
			// Simulators can't hold a button: `SIMCTL_CHILD_BABYPHONE_STOP_TEST=12 xcrun simctl launch …`
			if let seconds = ProcessInfo.processInfo.environment["BABYPHONE_STOP_TEST"].flatMap(Double.init) {
				DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { leave() }
			}
			#endif
		}
		.onDisappear {
			unit.stop()
			UIScreen.main.brightness = brightness
		}
		.onReceive(tick) { _ in
			if !dimmed && !showPairing && !showConnections && Date().timeIntervalSince(lastTouch) > 30 { dim() }
		}
		.onChange(of: unit.parents) { count in
			if count > shownParents { showPairing = false }   // the parent unit scanned the code
			shownParents = count
		}
		.sheet(isPresented: $showPairing, onDismiss: { lastTouch = Date() }) { PairingSheet(unit: unit) }
		.background(Color.clear.sheet(isPresented: $showConnections, onDismiss: { lastTouch = Date() }) {
			ConnectionsView(choice: unit.routes, connected: unit.parents > 0, other: "parent unit",
			                state: unit.state, inUse: { unit.routesInUse.contains($0) }, set: unit.setRoute, move: unit.setOrder)
		})
		.preferredColorScheme(.dark)
		.statusBar(hidden: true)
	}

	private var controls: some View {
		VStack(spacing: 28) {
			Spacer()
			Image(systemName: unit.parents > 0 ? "dot.radiowaves.left.and.right" : "antenna.radiowaves.left.and.right.slash")
				.font(.system(size: 56))
				.foregroundColor(unit.parents > 0 ? .green : .orange)
			Text(unit.parents == 0 ? "Waiting for the parent unit" :
				unit.parents == 1 ? "1 parent unit listening" : "\(unit.parents) parent units listening")
				.font(.title2)
			Button { showConnections = true } label: {
				Label(routesText, systemImage: "chevron.right").labelStyle(TrailingIcon())
			}
			.foregroundColor(.secondary)
			if unit.videoOn {
				Label("Camera on", systemImage: "video.fill").foregroundColor(.red)
			}
			if unit.parentTalking {
				Label("Parent is talking", systemImage: "waveform").foregroundColor(.green)
			}
			LevelBar(level: unit.level, threshold: nil).frame(width: 280, height: 14)
			Label(unit.volume < 0.01 ? "Volume is off, you can't be heard here" : "Volume \(Int((unit.volume * 100).rounded())) %",
			      systemImage: unit.volume < 0.01 ? "speaker.slash.fill" : "speaker.wave.2.fill")
				.foregroundColor(unit.volume < ParentUnit.quietVolume ? .orange : .secondary)
			if let problem = unit.problem {
				Text(problem).foregroundColor(.red).multilineTextAlignment(.center).padding(.horizontal)
			}

			VStack(spacing: 14) {
				HStack {
					Text("Name")
					TextField("Kids room", text: $editingName, onCommit: { commitName() })
						.textFieldStyle(.roundedBorder)
						.frame(width: 200)
				}
				Toggle("Front camera", isOn: $unit.frontCamera).frame(width: 260)
				Toggle("Night light", isOn: $nightLight).frame(width: 260)
					.onChange(of: nightLight) { UserDefaults.standard.set($0, forKey: "child.nightLight") }
				Button { showPairing = true } label: { Label("Pair a parent unit", systemImage: "qrcode") }
					.buttonStyle(.bordered)
			}
			.padding(.top, 20)

			Spacer()
			Button("Dim now") { dim() }
				.buttonStyle(.bordered)
			Text("Hold to stop")
				.font(.footnote)
				.foregroundColor(.secondary)
				.padding(10)
				.onLongPressGesture(minimumDuration: 2) { leave() }
		}
		.padding()
	}

	private func leave() {
		unit.stop(onPurpose: true)
		role = nil
	}

	private var routesText: String {
		let list = unit.parents > 0 && !unit.routesInUse.isEmpty ? Array(unit.routesInUse) : unit.routes.routes
		let names = unit.routes.all.filter(list.contains).map(\.title).joined(separator: ", ")
		return (unit.parents > 0 ? "over " : "reachable over ") + names
	}

	private func commitName() {
		let trimmed = editingName.trimmingCharacters(in: .whitespaces)
		if !trimmed.isEmpty && trimmed != unit.name { unit.name = trimmed }
	}

	private func dim() {
		commitName()
		UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
		dimmed = true
		UIScreen.main.brightness = 0
	}

	private func wake() {
		lastTouch = Date()
		if dimmed {
			dimmed = false
			UIScreen.main.brightness = brightness
		}
	}
}

/// A small chevron behind the text, for a line that opens something.
struct TrailingIcon: LabelStyle {
	func makeBody(configuration: Configuration) -> some View {
		HStack(spacing: 5) {
			configuration.title
			configuration.icon.font(.caption.weight(.semibold))
		}
	}
}

/// The code a parent unit scans once to listen to this child unit.
struct PairingSheet: View {
	@ObservedObject var unit: ChildUnit
	@Environment(\.dismiss) private var dismiss
	@State private var copied = false
	@State private var confirmNewCode = false

	var body: some View {
		ScrollView {
			VStack(spacing: 18) {
				Text("Pair a parent unit").font(.title2.bold())
				Text("On the parent unit, open Moonwave, pick Parent unit and tap Scan code.")
					.multilineTextAlignment(.center)
					.foregroundColor(.secondary)
				if let qr = unit.code.qrImage {
					Image(uiImage: qr)
						.interpolation(.none)
						.resizable()
						.scaledToFit()
						.padding(18)
						.background(Color.white, in: RoundedRectangle(cornerRadius: 16))
						.frame(maxWidth: 320)
						.accessibilityLabel("Pairing code for \(unit.name)")
				}
				Text(unit.name).font(.headline)
				Text("Whoever scans this code can listen. If it got out, make a new one.")
					.font(.footnote)
					.multilineTextAlignment(.center)
					.foregroundColor(.secondary)
				HStack(spacing: 12) {
					Button(copied ? "Copied" : "Copy code") { copy() }
					Button("New code") { confirmNewCode = true }
				}
				.buttonStyle(.bordered)
				Button("Done") { dismiss() }
					.buttonStyle(.borderedProminent)
			}
			.padding(24)
			.frame(maxWidth: .infinity)
		}
		.confirmationDialog("Make a new code?", isPresented: $confirmNewCode, titleVisibility: .visible) {
			Button("New code", role: .destructive) {
				unit.newCode()
				copied = false
			}
		} message: {
			Text("Parent units paired with the current code can't connect until they scan the new one.")
		}
	}

	/// For a parent unit without a camera, through Universal Clipboard. Gone again after two minutes.
	private func copy() {
		UIPasteboard.general.setItems([[UTType.utf8PlainText.identifier: unit.code.text]],
		                              options: [.expirationDate: Date().addingTimeInterval(120)])
		copied = true
	}
}

/// Horizontal loudness meter from -70 dBFS to -10 dBFS, with an optional alarm mark.
struct LevelBar: View {
	var level: Float
	var threshold: Float?

	static let floor: Float = -70
	static let ceiling: Float = -10
	static func fraction(_ db: Float) -> CGFloat {
		CGFloat(max(0, min(1, (db - floor) / (ceiling - floor))))
	}

	var body: some View {
		GeometryReader { geo in
			ZStack(alignment: .leading) {
				Capsule().fill(Color.white.opacity(0.12))
				Capsule()
					.fill(threshold.map { level >= $0 } == true ? Color.orange : Color.green)
					.frame(width: max(6, geo.size.width * Self.fraction(level)))
					.animation(.linear(duration: 0.1), value: level)
				if let threshold = threshold {
					Rectangle().fill(Color.white)
						.frame(width: 2)
						.offset(x: geo.size.width * Self.fraction(threshold) - 1)
				}
			}
		}
	}
}
