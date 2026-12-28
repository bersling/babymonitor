import SwiftUI

/// One route with its switch: what it is, whether it works right now and why not.
struct RouteRow: View {
	let route: Route
	let state: String
	let inUse: Bool
	let choice: RouteChoice
	let set: (Route, Bool) -> Void
	@State private var confirmOff = false

	/// The last one stays on, or the units could not find each other any more.
	private var onlyOne: Bool { choice.routes == [route] }

	var body: some View {
		Toggle(isOn: Binding(get: { choice.has(route) }, set: { on in
			if !on && inUse { confirmOff = true } else { set(route, on) }
		})) {
			HStack(alignment: .top, spacing: 12) {
				Image(systemName: route.icon).frame(width: 24).foregroundColor(inUse ? .green : .secondary)
				VStack(alignment: .leading, spacing: 3) {
					Text(route.title).font(.body.weight(.semibold))
					Text(state).font(.callout).foregroundColor(inUse ? .green : .secondary)
				}
			}
		}
		.disabled(onlyOne)
		.confirmationDialog("Turn off \(route.title)?", isPresented: $confirmOff, titleVisibility: .visible) {
			Button("Turn off", role: .destructive) { set(route, false) }
		} message: {
			Text("The units are connected over it right now. They will look for each other again.")
		}
	}
}

/// How the units reach each other. The same screen on both of them.
struct ConnectionsView: View {
	let choice: RouteChoice
	let connected: Bool
	/// "parent unit" on the child unit and the other way round.
	let other: String
	let state: (Route) -> String
	let inUse: (Route) -> Bool
	let set: (Route, Bool) -> Void
	let move: ([Route]) -> Void
	@Environment(\.dismiss) private var dismiss

	#if DEBUG
	/// For screenshots: `SIMCTL_CHILD_BABYPHONE_SHEET=1 xcrun simctl launch …`
	static let openAtLaunch = ProcessInfo.processInfo.environment["BABYPHONE_SHEET"] != nil
	#else
	static let openAtLaunch = false
	#endif

	var body: some View {
		List {
			Section {
				ForEach(choice.all, id: \.self) { route in
					VStack(alignment: .leading, spacing: 8) {
						RouteRow(route: route, state: state(route), inUse: inUse(route), choice: choice, set: set)
						Text(route.detail).font(.footnote).foregroundColor(.secondary)
					}
					.padding(.vertical, 6)
				}
				.onMove { from, to in
					var order = choice.all
					order.move(fromOffsets: from, toOffset: to)
					if order != choice.all { move(order) }
				}
			} header: {
				VStack(alignment: .leading, spacing: 8) {
					Text("Connections").font(.title2.bold()).foregroundColor(.primary)
					Text("Moonwave tries them from top to bottom and uses the first one that works. Drag to change the order.")
						.font(.callout).foregroundColor(.secondary)
				}
				.textCase(nil)
				.padding(.vertical, 12)
			} footer: {
				VStack(alignment: .leading, spacing: 20) {
					Label(connected ? "The \(other) gets the same settings." :
						"Not connected right now, so make the same change on the \(other).",
					      systemImage: connected ? "checkmark.circle" : "exclamationmark.circle")
						.font(.callout)
						.foregroundColor(connected ? .secondary : .orange)
					Button("Done") { dismiss() }
						.buttonStyle(.borderedProminent)
						.frame(maxWidth: .infinity)
				}
				.padding(.vertical, 12)
			}
		}
		.environment(\.editMode, .constant(.active))   // shows the handles; the switches keep working
	}
}
