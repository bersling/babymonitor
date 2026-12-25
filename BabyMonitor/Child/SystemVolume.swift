import AVFoundation
import MediaPlayer
import SwiftUI

/// The volume of this device, the one its buttons change. It decides how loud a parent's voice is.
///
/// An app may read it, but there is no official way to set it. Moving the slider inside an
/// `MPVolumeView` does it, as long as that view is in the window (`SystemVolumeHost`). Nothing says
/// whether it worked, so never assume it did: `level` is what the device reports.
final class SystemVolume {
	private(set) var level: Float = 0
	/// Main queue, whenever `level` has changed.
	var onChange: (() -> Void)?

	fileprivate let view = MPVolumeView()
	private var slider: UISlider? { view.subviews.lazy.compactMap { $0 as? UISlider }.first }
	private var observation: NSKeyValueObservation?
	#if DEBUG
	/// Simulators have no volume slider and always report 60 %. `SIMCTL_CHILD_BABYPHONE_VOLUME=0`
	/// starts with a pretend volume that can be set, and `BABYPHONE_VOLUME_FIXED=1` makes it ignore that.
	private var pretend = ProcessInfo.processInfo.environment["BABYPHONE_VOLUME"].flatMap(Float.init)
	#endif

	init() {
		level = read()
		observation = AVAudioSession.sharedInstance().observe(\.outputVolume) { [weak self] _, _ in
			DispatchQueue.main.async { self?.check() }
		}
	}

	func set(_ value: Float) {
		let value = max(0, min(1, value))
		#if DEBUG
		if pretend != nil {
			if ProcessInfo.processInfo.environment["BABYPHONE_VOLUME_FIXED"] == nil { pretend = value }
			check()
			return
		}
		#endif
		slider?.value = value
		DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.check() }
	}

	/// Also called every second: the notification doesn't come on a Mac.
	func check() {
		let now = read()
		guard abs(now - level) > 0.005 else { return }
		level = now
		onChange?()
	}

	private func read() -> Float {
		#if DEBUG
		if let pretend = pretend { return pretend }
		#endif
		// On a Mac the session always says 1, but the slider knows.
		if ProcessInfo.processInfo.isMacCatalystApp, let slider = slider { return slider.value }
		return AVAudioSession.sharedInstance().outputVolume
	}
}

/// Keeps the volume slider in the window, where it has to be to work. Barely opaque rather than hidden,
/// since a hidden one doesn't count.
struct SystemVolumeHost: View {
	let volume: SystemVolume

	var body: some View {
		Slider(volume: volume)
			.frame(width: 200, height: 40)
			.opacity(0.02)
			.allowsHitTesting(false)
			.accessibilityHidden(true)
	}

	private struct Slider: UIViewRepresentable {
		let volume: SystemVolume
		func makeUIView(context: Context) -> MPVolumeView { volume.view }
		func updateUIView(_ view: MPVolumeView, context: Context) {}
	}
}
