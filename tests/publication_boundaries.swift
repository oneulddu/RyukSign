import Foundation
import Combine
import AppKit
import SwiftUI
import Security

extension PublicationController {
	func coldLaunch() async { recover(); await cleanup?.value }
	func drained() async { await cleanup?.value }
}

enum FixtureIO {
	static var beforeCommit: Gate?
	static var cancelAtReplace = false
	static var toggle: Task<Void,Never>?
	static var prepared: ((URL) throws -> Void)?
	static var wrote: ((URL) -> Void)?
}

enum CrashKeychain {
	static func cut(_ operation: String) -> OSStatus {
		try! Data(operation.utf8).write(to: Fixture.root.appendingPathComponent("keychain-cut"), options: .atomic)
		_exit(73)
	}
	static func SecItemUpdate(_ q: CFDictionary, _ v: CFDictionary) -> OSStatus { cut("update") }
	static func SecItemDelete(_ q: CFDictionary) -> OSStatus { cut("delete") }
	static func SecItemAdd(_ q: CFDictionary, _ r: UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus { cut("add") }
}

struct UIImage {
	let cgImage: CGImage
	func pngData() -> Data? {
		let data = NSMutableData()
		guard let output = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { return nil }
		CGImageDestinationAddImage(output, cgImage, nil)
		return CGImageDestinationFinalize(output) ? data as Data : nil
	}
}
struct ObjectID {
	let id = UUID()
	var isTemporaryID = false
	func uriRepresentation() -> URL { URL(string: "x-coredata://fixture/" + id.uuidString)! }
}
final class AltSource: NSManagedObject {
	var objectID = ObjectID()
	var provenance: String? = "ordinary"
	var identifier: String?, name: String?, sourceURL: URL?, iconURL: URL?
	init(_ id: String, _ url: String) { identifier = id; sourceURL = URL(string: url) }
	static func fetchRequest() -> AltSource.Type { Self.self }
}
class NonExportableOrigin: NSManagedObject {}
extension LibraryContext {
	func fetch(_ request: AltSource.Type) throws -> [AltSource] { Storage.shared.rows }
}
final class Storage {
	static let shared = Storage()
	let context = LibraryContext()
	var rows: [AltSource] = []
	var denied: Set<String> = []
	var unreadable = false
	var isReady = true, populated = false
	func hasOnboardingContent() throws -> Bool { try requireReady(); return populated }
	func requireReady() throws { if unreadable { throw CocoaError(.fileReadCorruptFile) } }
	func withClassifiedSources<T>(_ body: ([AltSource], Set<String>) -> T) throws -> T {
		try requireReady()
		return body(rows, denied)
	}
}
enum BackupManifest { struct Source { let identifier: String, name: String?, url: URL, iconURL: URL? } }
enum RepositoryProvider: Equatable {
	case github
	static let didChange = Notification.Name("token")
	static let generationLock = NSLock()
	static var revision = UUID()
	static var generation: UUID { generationLock.withLock { revision } }
	var keychainQuery: [String: Any] { [:] }
}
enum PremiumAuthority {
	static let didChange = Notification.Name("premium")
	static var installationFile: URL { Fixture.root.appendingPathComponent("installation/id") }
	struct AttemptKind: Equatable { func retains(_ a: URL, _ b: URL) -> Bool { false } }
}
enum NBFetchService {
	static var response: HTTPURLResponse!
	static var redirected: URLRequest?
	static func uncachedData(for request: URLRequest, delegate: URLSessionTaskDelegate?) async throws -> (Data, URLResponse) {
		if let redirected {
			let task = URLSession.shared.dataTask(with: request)
			delegate!.urlSession!(URLSession.shared, task: task, willPerformHTTPRedirection: HTTPURLResponse(url: request.url!, statusCode: 302, httpVersion: nil, headerFields: nil)!,
								  newRequest: redirected, completionHandler: { _ in })
		}
		return (Data("1".utf8), response)
	}
}
@MainActor class UIViewController {
	var presentedViewController: UIViewController?
	var rejects = false, presentations = 0
	var isBeingDismissed = false
	func dismiss(animated: Bool) {}
	func present(_ sheet: UIViewController, animated: Bool) {
		presentations += 1
		if !rejects { presentedViewController = sheet }
	}
}
@MainActor protocol UIViewRepresentable { typealias Context = Void }
@MainActor class UIView { var window: UIWindow? }
@MainActor class UIWindow { var windowScene: UIWindowScene? = UIWindowScene(); var rootViewController: UIViewController? }
@MainActor class UIWindowScene {
	enum Activation { case foregroundActive }
	var activationState = Activation.foregroundActive
}
enum SourceProvenance: String { case ordinary, verifiedCatalog }
extension Notification.Name { static let NSManagedObjectContextDidSave = Self("save") }
struct FetchFixture {
	static var result: [AltSource: SourceObservation] = [:]
	static var fetch: (() async -> Void)?
}
final class SourcesViewModel {
	static let shared = SourcesViewModel()
	typealias Settled = @MainActor ([AltSource: SourceObservation]) async -> Bool
	typealias Check = (deny: @MainActor (AltSource) -> Void, classificationFailed: @MainActor () -> Void, settle: Settled)
	var beginCheck: (@MainActor () -> Check)?
	var catalogs: [AltSource: ASRepository] = [:]
	var acquisitionPaths: [AltSource: [URL]] = [:]
	func verifiedListing(where matches:(AltSource)->Bool) -> (AltSource,ASRepository,[URL])? {
		catalogs.first { matches($0.key) }.map { ($0.key,$0.value,acquisitionPaths[$0.key] ?? [$0.key.sourceURL!]) }
	}
	func anonymousCatalog(for app: ASRepository.App) -> (AltSource, ASRepository, [URL])? {
		catalogs.first { $0.value.apps.contains { $0.uuid == app.uuid } }.map { ($0.key, $0.value, acquisitionPaths[$0.key] ?? [$0.key.sourceURL!]) }
	}
	func invalidateFetchKey(clearProvenance: Bool = true) { if clearProvenance { catalogs.removeAll() } }
	@MainActor func fetchSources(_ rows: [AltSource], refresh: Bool) async {}
	@MainActor func backgroundCheck(_ rows: [AltSource], begin: @escaping @MainActor () -> Check) async -> Bool {
		let settle = begin()
		await FetchFixture.fetch?()
		return await settle.settle(FetchFixture.result)
	}
}
enum UIApplication {
	static let protectedDataDidBecomeAvailableNotification = Notification.Name("unlock")
	enum State { case active, inactive, background }
	static let shared = Application()
	final class Application { var applicationState: State = .active }
}
@MainActor final class Gate {
	private var entered = false, open = false
	private var arrived: CheckedContinuation<Void, Never>?, blocked: [CheckedContinuation<Void, Never>] = []
	func hold() async {
		entered = true; arrived?.resume(); arrived = nil
		if !open { await withCheckedContinuation { blocked.append($0) } }
	}
	func wait() async { if !entered { await withCheckedContinuation { arrived = $0 } } }
	func release() { open = true; for waiter in blocked { waiter.resume() }; blocked.removeAll() }
}
enum UNAuthorizationStatus { case authorized, provisional, ephemeral, notDetermined, denied }
enum Option: Hashable { case alert, sound, badge, providesAppNotificationSettings }
enum Sound { case `default` }
final class UNMutableNotificationContent { var title = "", body = ""; var sound: Sound? }
struct Request { let identifier: String, content: UNMutableNotificationContent, trigger: Int? }
struct Delivered { let request: Request }
struct Response { let notification: Delivered; let actionIdentifier: String }
let UNNotificationDefaultActionIdentifier = "default"
enum Presentation: Hashable { case banner, badge, sound }
typealias UNNotification = Delivered
typealias UNNotificationResponse = Response
typealias UNNotificationPresentationOptions = Set<Presentation>
protocol UNUserNotificationCenterDelegate {}
class DownloadManager {}
@MainActor final class UNUserNotificationCenter {
	static let instance = UNUserNotificationCenter()
	static func current() -> UNUserNotificationCenter { instance }
	var pending: [String: Request] = [:], delivered: [String: Request] = [:]
	var added: [Request] = []
	var invoked: [Request] = [], onInvoke: ((Request)->Void)?
	var addGate: Gate?, permissionGate: Gate?
	var enumerationGate: Gate?, onAdd: (() -> Void)?
	var addsBeforeGate = 0
	var status = UNAuthorizationStatus.authorized, grants = true, prompts = 0, failNext = false
	struct Settings { let authorizationStatus: UNAuthorizationStatus }
	func requestAuthorization(options: Set<Option>) async throws -> Bool {
		prompts += 1; await permissionGate?.hold(); status = grants ? .authorized : .denied; return grants
	}
	func notificationSettings() async -> Settings { .init(authorizationStatus: status) }
	func pendingNotificationRequests() async -> [Request] { let snapshot = Array(pending.values); await enumerationGate?.hold(); return snapshot }
	func deliveredNotifications() async -> [Delivered] { delivered.values.map(Delivered.init) }
	func removePendingNotificationRequests(withIdentifiers ids: [String]) { for id in ids { pending[id] = nil } }
	func removeDeliveredNotifications(withIdentifiers ids: [String]) { for id in ids { delivered[id] = nil } }
	func add(_ req: Request) async throws {
		invoked.append(req); onInvoke?(req)
		if addsBeforeGate > 0 { addsBeforeGate -= 1 } else { await addGate?.hold() }
		if failNext { failNext = false; throw CocoaError(.fileWriteUnknown) }
		pending[req.identifier] = req; delivered[req.identifier] = req; added.append(req)
		onAdd?()
	}
}
enum WidgetCenter {
	static let shared = Center()
	static var groupAvailable = true
	static var onReload: (() -> Void)?
	struct Center {
		func reloadTimelines(ofKind: String) {
			let action = WidgetCenter.onReload
			WidgetCenter.onReload = nil
			action?()
		}
	}
}
class BGAppRefreshTask {
	var expirationHandler: (() -> Void)?
	var outcomes: [Bool] = []
	func setTaskCompleted(success: Bool) { outcomes.append(success) }
}
class BGAppRefreshTaskRequest {
	let identifier: String
	var earliestBeginDate: Date?
	init(identifier: String) { self.identifier = identifier }
}
final class BGTaskScheduler {
	static let shared = BGTaskScheduler()
	var scheduled: Set<String> = []
	func submit(_ request: BGAppRefreshTaskRequest) throws { scheduled.insert(request.identifier) }
	func cancel(taskRequestWithIdentifier id: String) { scheduled.remove(id) }
}
final class CertificateAutoImporter {
	static let shared = CertificateAutoImporter()
	func importBundledCertificatesIfNeeded() { Storage.shared.populated = true }
}
enum InstallService { static var isAvailable = false }
enum LocalCertificate {
	static var isTrusted = false, prepared = false
	static func prepare() throws { prepared = true }
}
enum LocalCertificateProfileServer {
	static var opened = false
	static func open() throws { opened = true }
}
struct LazyImage: View {
	static var requests: [URL] = []
	init(url: URL?) { if let url { Self.requests.append(url) } }
	var body: some View { EmptyView() }
}
protocol TimelineEntry {}
protocol TimelineProvider {}
struct ContextPreview { let isPreview: Bool }
extension TimelineProvider { typealias Context = ContextPreview }
struct Timeline<Entry> {
	enum Policy { case atEnd, never }
	let entries: [Entry], policy: Policy
}
