import SwiftUI
import Combine

@MainActor final class LocalNavigation: ObservableObject {
	struct Request: Identifiable, Equatable {
		let id = UUID()
		let intent: LocalIntent
	}
	static let shared = LocalNavigation()
	@Published private(set) var requests: [Request] = []
	func enqueue(_ intent: LocalIntent) { requests.append(.init(intent: intent)) }
	func acknowledge(_ id: UUID) { if requests.first?.id == id { requests.removeFirst() } }
	enum Choice: Equatable { case onboarding, destination(Request), release, crash(CrashReport) }
	func next(ready: Bool, setup: Bool, update: Bool) -> Choice? {
		guard ready else { return nil }
		if setup { return .onboarding }
		if let request = requests.first { return .destination(request) }
		return update ? .release : nil
	}
	static func present(from root: UIViewController, make: () -> UIViewController) -> UIViewController? {
		guard root.presentedViewController == nil else { return nil }
		let sheet = make()
		root.present(sheet, animated: true)
		return root.presentedViewController === sheet ? sheet : nil
	}
}

struct RootPresentation: ViewModifier {
	@Environment(\.scenePhase) private var phase
	@ObservedObject var remote: RemoteControlCoordinator
	@ObservedObject private var storage = Storage.shared
	@ObservedObject private var queue = LocalNavigation.shared
	@ObservedObject private var installer = InstallQueue.shared
	@ObservedObject private var updater = SelfUpdateManager.shared
	@AppStorage(OnboardingState.key) private var onboarding = ""
	@AppStorage(SelfUpdateManager.autoCheckKey) private var autoCheck = true
	@State private var pairing = false
	@State private var crash: CrashReport?
	private var pairingActivity: AnyPublisher<Bool, Never> {
		if #available(iOS 27, *) { return OnDevicePairing.shared.$state.map(\.isActive).removeDuplicates().eraseToAnyPublisher() }
		return Just(false).eraseToAnyPublisher()
	}
	private var ready: Bool {
		guard phase == .active, storage.isReady, OnboardingState(rawValue: onboarding) != nil, !pairing, remote.prompt == nil, installer.current == nil else { return false }
		switch updater.phase { case .idle, .done, .failed: return true; default: return false }
	}
	func body(content: Content) -> some View {
		content
			.onAppear { if crash == nil { crash = CrashReporter.takeLastReport() } }
			.onReceive(pairingActivity) { pairing = $0 }
			.background {
				SceneSheetSeat(choice: (ready && onboarding == OnboardingState.complete.rawValue ? crash.map(LocalNavigation.Choice.crash) : nil) ?? queue.next(ready: ready, setup: onboarding != OnboardingState.complete.rawValue,
												 update: autoCheck && updater.presentUpdatePrompt && updater.automaticRelease != nil), make: { choice, close in
					let host = UIHostingController(rootView: page(choice, close: close).environment(\.managedObjectContext, storage.context))
					host.isModalInPresentation = choice == .onboarding
					return host
				}, releasePrompt: { updater.presentUpdatePrompt = $0 }).frame(width: 0, height: 0)
			}
	}
	@ViewBuilder private func page(_ choice: LocalNavigation.Choice, close: @escaping () -> Void) -> some View {
		switch choice {
		case .onboarding: LocalOnboarding { onboarding = OnboardingState.complete.rawValue; close() }
		case let .destination(request): LocalDestination(intent: request.intent, close: close, acknowledge: { queue.acknowledge(request.id) })
		case .release: if let release = updater.automaticRelease { SelfUpdateSheet(release: release) }
		case let .crash(report): CrashReportView(report: report).onAppear { crash = nil }
		}
	}
}

private struct SceneSheetSeat: UIViewRepresentable {
	let choice: LocalNavigation.Choice?
	let make: (LocalNavigation.Choice, @escaping () -> Void) -> UIViewController
	let releasePrompt: (Bool) -> Void
	func makeUIView(context: Context) -> Seat { Seat() }
	func updateUIView(_ view: Seat, context: Context) { view.offer = self; view.arm() }
	static func dismantleUIView(_ view: Seat, coordinator: ()) { view.disarm() }

	final class Seat: UIView {
		var offer: SceneSheetSeat?
		private weak var owned: UIViewController?
		private var active: LocalNavigation.Choice?
		private var observer: CFRunLoopObserver?
		func arm() {
			guard offer?.choice != nil else { disarm(); return }
			guard observer == nil else { return }
			// A foreign UIKit sheet can dismiss without changing any SwiftUI binding.
			observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, true, 0) { [weak self] _, _ in
				MainActor.assumeIsolated { self?.presentWhenFree() }
			}
			CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
		}
		func disarm() {
			if let observer { CFRunLoopObserverInvalidate(observer) }
			observer = nil
		}
		private func presentWhenFree() {
			guard let offer, let choice = offer.choice, let window, window.windowScene?.activationState == .foregroundActive,
				  let root = window.rootViewController else { return }
			if let owned, root.presentedViewController === owned {
				if active == .release, choice != .release, !owned.isBeingDismissed, owned.presentedViewController == nil {
					offer.releasePrompt(true)
					owned.dismiss(animated: true)
				}
				return
			}
			guard let sheet = LocalNavigation.present(from: root, make: {
				offer.make(choice) { [weak self] in self?.owned?.dismiss(animated: true) }
			}) else { return }
			owned = sheet
			active = choice
			disarm()
			if choice == .release { offer.releasePrompt(false) }
		}
	}
}

private struct LocalDestination: View {
	let intent: LocalIntent
	let close: () -> Void
	let acknowledge: () -> Void
	@ObservedObject private var publisher = PublicationController.shared
	@ObservedObject private var checker = AppUpdateChecker.shared
	@ObservedObject private var updater = SelfUpdateManager.shared
	@FetchRequest(sortDescriptors: [NSSortDescriptor(keyPath: \AltSource.name, ascending: true)]) private var sources: FetchedResults<AltSource>
	var body: some View {
		NavigationStack {
			Group {
				switch intent {
				case .downloads:
					DownloadsView()
				case .updates:
					List {
						if let release = updater.available {
							NavigationLink("RyukSign \(release.version)") { SelfUpdateSheet(release: release) }
						}
						ForEach(checker.updates) { update in
							NavigationLink { UpdatePickerView(route: .init(key: update.id, sourceIDs: nil)) }
								label: { VStack(alignment: .leading) { Text(verbatim: update.name); Text(verbatim: update.best.version).font(.caption) } }
						}
						if checker.updates.isEmpty, updater.available == nil { Text("No available updates") }
					}.navigationTitle("Updates")
				case .news(let token):
					if let story = publisher.resolve(token) {
						ScrollView { LocalStoryContent(story: story) }.navigationTitle("Source News")
					} else { localSources }
				case .sources: localSources
				}
			}
			.toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done", action: close) } }
			.onAppear(perform: acknowledge)
		}
	}
	private var localSources: some View {
		List {
			if sources.isEmpty { Text("No sources added") }
			ForEach(sources) { source in
				NavigationLink {
					SourceAppsView(object: [source], viewModel: .shared, onRefresh: { await SourcesViewModel.shared.fetchSources(sources, refresh: true) })
				} label: { Text(verbatim: source.name ?? "Source") }
			}
		}.navigationTitle("Sources")
	}
}

struct LocalStoryContent: View {
	let story: PublicProjection.Story
	var body: some View {
		VStack(alignment: .leading, spacing: 16) {
			Text(verbatim: story.title).font(.title.bold())
			Text(verbatim: story.caption)
			if let article = story.article { Link("Open article", destination: article) }
		}.padding()
	}
}
