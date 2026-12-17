import SwiftUI

struct ParentView: View {
	@StateObject private var unit = ParentUnit()
	@Binding var role: Role?
	@Environment(\.scenePhase) private var scenePhase
	@GestureState private var holdingTalk = false
	@State private var scanning = false
	@State private var pasteProblem: String?

	/// A column this wide on an iPad or a big Mac window, so the controls don't stretch across.
	private static let maxWidth: CGFloat = 760
	private var paired: Bool { !unit.pairings.isEmpty }
	private var refused: Bool { unit.target.map(unit.refused.contains) ?? false }

	var body: some View {
		ScrollView {
			VStack(spacing: 16) {
				header
				if unit.lostAlarm { lostBanner }
				if let problem = unit.problem {
					Text(problem).foregroundColor(.red).font(.callout).frame(maxWidth: .infinity, alignment: .leading)
				}
				if !paired || refused { pairCard }
				if paired {
					if unit.wantsVideo { video }
					sound
					settings
					events
				}
				Text("Hold to leave parent mode")
					.font(.footnote)
					.foregroundColor(.secondary)
					.padding(12)
					.onLongPressGesture(minimumDuration: 1) { role = nil }
			}
			.padding()
			.frame(maxWidth: Self.maxWidth)
			.frame(maxWidth: .infinity)
		}
		.safeAreaInset(edge: .bottom) { if paired { talkButton } }
		.sheet(isPresented: $scanning) { ScanSheet { unit.pair($0) } }
		.onAppear { unit.start() }
		.onDisappear { unit.stop() }
		.onChange(of: scenePhase) { unit.setForeground($0 == .active) }
	}

	// MARK: talk

	/// Hold to talk, let go to stop. A @GestureState resets by itself when the
	/// gesture is cancelled, so the microphone can't get stuck on.
	private var talkButton: some View {
		let enabled = unit.link == .live
		return Label(unit.talking ? "Talking…" : "Hold to talk", systemImage: unit.talking ? "mic.fill" : "mic")
			.font(.title3.weight(.semibold))
			.foregroundColor(.white)
			.frame(maxWidth: .infinity, minHeight: 58)
			.background(unit.talking ? Color.red : enabled ? Color.accentColor : Color.gray,
			            in: RoundedRectangle(cornerRadius: 16))
			.opacity(enabled ? 1 : 0.5)
			.gesture(DragGesture(minimumDistance: 0).updating($holdingTalk) { _, holding, _ in holding = true })
			.onChange(of: holdingTalk) { $0 ? unit.startTalking() : unit.stopTalking() }
			.frame(maxWidth: Self.maxWidth - 32)
			.padding(.horizontal)
			.padding(.vertical, 8)
			.frame(maxWidth: .infinity)
			.background(.bar)
	}

	// MARK: pairing

	private var pairCard: some View {
		VStack(alignment: .leading, spacing: 12) {
			Label(refused ? "\(unit.childName) has a new code" : "Pair with the child unit", systemImage: "qrcode.viewfinder")
				.font(.headline)
			Text(refused
				? "Scan the code on the child unit again. It's under “Pair a parent unit”."
				: "On the child unit, tap “Pair a parent unit” and scan the code it shows.")
				.font(.callout)
				.foregroundColor(.secondary)
			HStack(spacing: 12) {
				Button { scanning = true } label: { Label("Scan code", systemImage: "camera") }
					.buttonStyle(.borderedProminent)
				pasteButton
			}
			if let pasteProblem = pasteProblem {
				Text(pasteProblem).font(.caption).foregroundColor(.red)
			}
			if !unit.strangers.isEmpty && !refused {
				Text("Child units on this Wi-Fi: \(unit.strangers.map(\.name).joined(separator: ", "))")
					.font(.caption)
					.foregroundColor(.secondary)
			}
		}
		.frame(maxWidth: .infinity, alignment: .leading)
		.card()
	}

	/// For a parent unit without a camera: the child unit can copy its code, and the clipboard
	/// reaches the Mac or iPad through Universal Clipboard.
	@ViewBuilder private var pasteButton: some View {
		if #available(iOS 16, *) {
			PasteButton(payloadType: String.self) { texts in
				DispatchQueue.main.async { pasted(texts.first) }
			}
		} else {
			Button { pasted(UIPasteboard.general.string) } label: { Label("Paste", systemImage: "doc.on.clipboard") }
				.buttonStyle(.bordered)
		}
	}

	private func pasted(_ text: String?) {
		guard let code = text.flatMap(PairingCode.init(text:)) else {
			pasteProblem = "The clipboard has no Moonwave code. Tap “Copy code” on the child unit first."
			return
		}
		pasteProblem = nil
		unit.pair(code)
	}

	// MARK: header

	private var header: some View {
		VStack(alignment: .leading, spacing: 4) {
			HStack {
				Text(unit.status?.name ?? unit.current?.name ?? "Moonwave").font(.largeTitle.bold())
				Spacer()
				if paired { childMenu }
			}
			HStack(spacing: 6) {
				Circle().fill(linkColor).frame(width: 10, height: 10)
				Text(linkText).foregroundColor(.secondary)
				Spacer()
				if let status = unit.status, unit.link == .live, status.battery >= 0 {
					battery(status)
				}
			}
		}
	}

	private var childMenu: some View {
		Menu {
			if unit.pairings.count > 1 {
				ForEach(unit.pairings, id: \.id) { child in
					Button { unit.choose(child.id) } label: {
						if child.id == unit.target { Label(child.name, systemImage: "checkmark") } else { Text(child.name) }
					}
				}
				Divider()
			}
			Button { scanning = true } label: { Label("Pair a child unit", systemImage: "qrcode.viewfinder") }
			if let current = unit.current {
				Button(role: .destructive) { unit.forget(current.id) } label: {
					Label("Forget \(current.name)", systemImage: "trash")
				}
			}
		} label: {
			Image(systemName: "ellipsis.circle").font(.title3).padding(8)
		}
	}

	private var linkColor: Color {
		if !paired { return .gray }
		switch unit.link {
		case .live: return .green
		case .connecting, .searching: return .yellow
		case .lost: return unit.lostAlarm ? .red : .yellow
		}
	}

	private var linkText: String {
		if !paired { return "Not paired yet" }
		if refused && unit.link != .live { return "Waiting for the new code" }
		switch unit.link {
		case .live: return "Connected"
		case .connecting: return "Connecting…"
		case .searching: return "Looking for \(unit.childName)…"
		case .lost: return unit.lostAlarm ? "Connection lost" : "Reconnecting…"
		}
	}

	private func battery(_ status: ChildStatus) -> some View {
		let percent = Int((status.battery * 100).rounded())
		let low = percent <= 20 && !status.charging
		return Label("\(percent) %", systemImage: status.charging ? "battery.100.bolt" : percent <= 20 ? "battery.25" : "battery.75")
			.foregroundColor(low ? .red : .secondary)
			.font(.callout.monospacedDigit())
	}

	private var lostBanner: some View {
		VStack(spacing: 10) {
			Label("No sound from the child unit", systemImage: "exclamationmark.triangle.fill").font(.headline)
			Text("Is the child unit still on, and are you on the same Wi-Fi? It reconnects on its own.")
				.font(.callout).multilineTextAlignment(.center)
			Button("Silence alarm") { unit.acknowledgeAlarm() }
				.buttonStyle(.borderedProminent).tint(.white).foregroundColor(.red)
		}
		.foregroundColor(.white)
		.padding()
		.frame(maxWidth: .infinity)
		.background(Color.red, in: RoundedRectangle(cornerRadius: 14))
	}

	// MARK: video

	private var video: some View {
		ZStack(alignment: .bottomTrailing) {
			Group {
				if let frame = unit.frame {
					Image(uiImage: rotated(frame, unit.rotation)).resizable().scaledToFit()
				} else {
					Text(unit.status?.videoError ?? (unit.link == .live ? "Starting camera…" : "No picture"))
						.foregroundColor(.secondary)
						.frame(maxWidth: .infinity, minHeight: 200)
				}
			}
			.frame(maxWidth: .infinity)
			.background(Color.black)
			.clipShape(RoundedRectangle(cornerRadius: 14))
			Button { unit.rotation = (unit.rotation + 1) % 4 } label: {
				Image(systemName: "rotate.right").padding(10).background(.ultraThinMaterial, in: Circle())
			}
			.padding(8)
		}
	}

	private func rotated(_ image: UIImage, _ quarterTurns: Int) -> UIImage {
		guard let cg = image.cgImage else { return image }
		let orientation: [UIImage.Orientation] = [.up, .right, .down, .left]
		return UIImage(cgImage: cg, scale: 1, orientation: orientation[quarterTurns % 4])
	}

	// MARK: sound

	private var sound: some View {
		let audible = unit.mode == .always || unit.audibleUntil > Date()
		return VStack(alignment: .leading, spacing: 10) {
			HStack {
				Image(systemName: audible ? "speaker.wave.2.fill" : "speaker.slash.fill")
					.foregroundColor(audible ? .accentColor : .secondary)
					.frame(width: 28)
				LevelBar(level: unit.link == .live ? unit.level : -90, threshold: unit.threshold)
					.frame(height: 16)
			}
			if unit.tooClose && audible && unit.link == .live {
				Text("The child unit is close, so the sound is turned down.")
					.font(.caption).foregroundColor(.secondary)
			}
			Picker("Listen", selection: $unit.mode) {
				Text("Always on").tag(ParentUnit.Mode.always)
				Text("Only on noise").tag(ParentUnit.Mode.onNoise)
			}
			.pickerStyle(.segmented)
			Toggle(isOn: $unit.wantsVideo) { Label("Video", systemImage: "video") }
		}
		.card()
	}

	private var settings: some View {
		VStack(alignment: .leading, spacing: 6) {
			Text("Volume").font(.subheadline.weight(.semibold))
			HStack {
				Image(systemName: "speaker.fill").foregroundColor(.secondary)
				Slider(value: $unit.gain, in: 0.5...12)
				Image(systemName: "speaker.wave.3.fill").foregroundColor(.secondary)
			}
			Text("Noise alarm at the white mark, now \(Int(unit.threshold)) dB")
				.font(.subheadline.weight(.semibold))
				.padding(.top, 8)
			HStack {
				Text("quiet").font(.caption).foregroundColor(.secondary)
				Slider(value: $unit.threshold, in: LevelBar.floor...LevelBar.ceiling)
				Text("loud").font(.caption).foregroundColor(.secondary)
			}
			Text("Set the mark just above the meter while the room is quiet.")
				.font(.caption).foregroundColor(.secondary)
		}
		.card()
	}

	// MARK: events

	private var events: some View {
		VStack(alignment: .leading, spacing: 8) {
			HStack {
				Text("Noise").font(.subheadline.weight(.semibold))
				Spacer()
				if !unit.events.isEmpty {
					Button("Clear") { unit.clearEvents() }.font(.subheadline)
				}
			}
			if unit.events.isEmpty {
				Text("Nothing yet").foregroundColor(.secondary)
			} else {
				ForEach(unit.events.prefix(20), id: \.self) { date in
					Text(date, style: .time).font(.body.monospacedDigit())
				}
			}
		}
		.frame(maxWidth: .infinity, alignment: .leading)
		.card()
	}
}

private extension View {
	func card() -> some View {
		padding()
			.background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14))
	}
}
