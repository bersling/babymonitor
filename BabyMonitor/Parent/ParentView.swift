import SwiftUI

struct ParentView: View {
	@StateObject private var unit = ParentUnit()
	@Binding var role: Role?
	@Environment(\.scenePhase) private var scenePhase
	@GestureState private var holdingTalk = false

	var body: some View {
		ScrollView {
			VStack(spacing: 16) {
				header
				if unit.lostAlarm { lostBanner }
				if let problem = unit.problem {
					Text(problem).foregroundColor(.red).font(.callout).frame(maxWidth: .infinity, alignment: .leading)
				}
				if unit.wantsVideo { video }
				sound
				settings
				events
				Text("Hold to leave parent mode")
					.font(.footnote)
					.foregroundColor(.secondary)
					.padding(12)
					.onLongPressGesture(minimumDuration: 1) { role = nil }
			}
			.padding()
		}
		.safeAreaInset(edge: .bottom) { talkButton }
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
			.padding(.horizontal)
			.padding(.vertical, 8)
			.background(.bar)
	}

	// MARK: header

	private var header: some View {
		HStack(alignment: .firstTextBaseline) {
			VStack(alignment: .leading, spacing: 4) {
				Text(unit.status?.name ?? "Moonwave").font(.largeTitle.bold())
				HStack(spacing: 6) {
					Circle().fill(linkColor).frame(width: 10, height: 10)
					Text(linkText).foregroundColor(.secondary)
				}
			}
			Spacer()
			if let status = unit.status, unit.link == .live, status.battery >= 0 {
				battery(status)
			}
		}
		.overlay(alignment: .topTrailing) {
			if unit.children.count > 1 {
				Menu {
					ForEach(unit.children, id: \.self) { name in Button(name) { unit.choose(name) } }
				} label: { Image(systemName: "list.bullet").padding(8) }
				.offset(y: -36)
			}
		}
	}

	private var linkColor: Color {
		switch unit.link {
		case .live: return .green
		case .connecting, .searching: return .yellow
		case .lost: return unit.lostAlarm ? .red : .yellow
		}
	}

	private var linkText: String {
		switch unit.link {
		case .live: return "Connected"
		case .connecting: return "Connecting…"
		case .searching: return unit.children.isEmpty ? "Looking for the child unit…" : "Found \(unit.children.joined(separator: ", "))"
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
