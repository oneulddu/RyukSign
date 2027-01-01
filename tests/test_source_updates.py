"""Production grouped updates/origin persistence with disposable service boundaries.

Core Data reads and downloads are stubs; Combine scheduling, repository decoding,
update computation, favorites and origin-file persistence are production Swift.
"""
from pathlib import Path
import os
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]


def production(path, excluding=()):
    return "\n".join(line for line in (ROOT / path).read_text().splitlines()
                     if line not in {"import " + module for module in excluding})


def repository():
    return production("AltSourceKit/Sources/AltSourceKit/Models/ASRepository.swift", ("SwiftUI",)) + "\n" + production(
        "AltSourceKit/Sources/AltSourceKit/Extensions/Array/Array+safe.swift")


def declaration(source, signature):
    start = source.index(signature)
    end = source.index("{", start) + 1
    depth = 1
    while depth:
        depth += (source[end] == "{") - (source[end] == "}")
        end += 1
    return source[start:end]


def github_repository_parser():
    return '\n'.join([
        declaration(production('RyukSign/Backend/GitHub/GitHubClient.swift'), 'struct GitHubRepository:'),
        'enum AuthRedirectPolicy {',
        declaration(production('NimbleKit/Sources/NimbleJSON/AuthRedirectPolicy.swift'), 'public static func isHTTPS('),
        '}\nenum RepositoryError: Error { case invalidURL }',
        declaration(production('RyukSign/Backend/GitHub/RepositoryAuth.swift'), 'enum RepositoryPath'),
    ])


def update_dependencies():
    source = production("RyukSign/Utilities/GitHub/GitHubSource.swift")
    info = production("RyukSign/Utilities/GitHub/GitHubAppInfo.swift")
    return "\n".join([
        "import CommonCrypto",
        "extension String {", declaration(production("RyukSign/Utilities/CertificateAutoImporter.swift"), "func sha256()"), "}",
        declaration(source, "struct GitHubSource:"),
        "enum GitHubAppInfo {", next(line for line in info.splitlines() if "static let _identifiersKey =" in line),
        declaration(info, "private static func _key("), declaration(info, "static func identifier("), "}",
        declaration(source, "extension ASRepository.App {"),
        production("RyukSign/Backend/Observable/HiddenApps.swift", ("AltSourceKit",)),
        production("RyukSign/Utilities/CleanupRules.swift", ("AltSourceKit",)).replace("RyukSignAPI.isPremium", "false"),
        production("RyukSign/Backend/Observable/SourceCollections.swift", ("AltSourceKit",)),
    ])


def ranking(checker):
    return "\n".join([declaration(checker, "nonisolated private static func _key("),
                      declaration(checker, "nonisolated private static func _ids("),
                      checker[checker.index("struct SourceSnapshot:"):]])


SUPPORT = r'''
import Foundation
import Combine
import OSLog
// Color rendering is outside these backend fixtures.
public struct Color: Codable, Hashable, Sendable {}
enum Fixture {
 static let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
 static let defaultsName = "source-fixture-" + UUID().uuidString
 static let defaults = UserDefaults(suiteName: defaultsName)!
}
extension Logger { static let misc = Logger(subsystem: "SourceFixture", category: "test") }
func check(_ value: @autoclosure () -> Bool, _ message: String) {
 if !value() { print("FAIL: " + message); exit(1) }
}
'''

STUBS = r'''
class NSManagedObject: NSObject {}
let NSInsertedObjectsKey = "inserted"
let NSDeletedObjectsKey = "deleted"
let NSUpdatedObjectsKey = "updated"
extension Notification.Name {
 static let NSManagedObjectContextObjectsDidChange = Notification.Name("library")
 static let skippedUpdatesChanged = Notification.Name("ignored")
}
protocol AppInfoPresentable {
 var uuid: String? { get }
 var identifier: String? { get }
 var originalIdentifier: String? { get }
 var name: String? { get }
 var version: String? { get }
}
class Row: NSManagedObject, AppInfoPresentable {
 var uuid: String?
 var identifier: String?
 var originalIdentifier: String?
 var name: String? = "Library"
 var version: String?
 init(_ uuid: String, _ id: String?, _ version: String?) {
  self.uuid = uuid; self.identifier = id; self.version = version
 }
}
final class Signed: Row { static func fetchRequest() -> Signed.Type { Self.self } }
final class Imported: Row { static func fetchRequest() -> Imported.Type { Self.self } }
final class Context: NSObject {
 var signed: [Signed] = []
 var imported: [Imported] = []
 var unreadable = false
 var hasChanges = false
 func fetch(_ request: Signed.Type) throws -> [Signed] { signed }
 func fetch(_ request: Imported.Type) throws -> [Imported] {
  if unreadable { throw NSError(domain: "UnreadableImported", code: 1) }
  return imported
 }
}
final class Storage: ObservableObject {
 var savedSources: [AltSource] = []
 func getSources() -> [AltSource] { savedSources }
 func getAllApps() -> [AppInfoPresentable] { context.signed as [Row] + context.imported as [Row] }
 func committedAuthorityRows() throws -> PremiumAuthority.Rows { .init(transactionID:nil,witnesses:[]) }
 static let shared = Storage()
 @Published var isReady = false
 let context = Context()
 var onRead: (() -> Void)?
 func requireReady() throws {
  if let callback = onRead { onRead = nil; DispatchQueue.main.async(execute: callback) }
  if !isReady { throw NSError(domain: "UnavailableLibrary", code: 1) }
 }
 func app(withUuid uuid: String) -> AppInfoPresentable? {
  (context.signed as [Row] + context.imported as [Row]).first { $0.uuid == uuid }
 }
}
final class AltSource: NSObject {
 let iconURL: URL? = nil
 let sourceURL: URL? = nil
 let identifier: String?
 let name: String?
 init(_ id: String?) { identifier = id; name = id }
}
final class SourcesViewModel: ObservableObject {
 static let shared = SourcesViewModel()
 private var privateCatalogs = Set<AltSource>()
 @Published var sources: [AltSource: ASRepository] = [:]
 @MainActor func admit(_ decoded: [AltSource: ASRepository]) {
  sources = Dictionary(uniqueKeysWithValues: decoded.map {
   ($0.key, repository($0.value, attributedTo: $0.key))
  })
 }
 // PRODUCTION_SOURCE_ATTRIBUTION
}
final class SkippedUpdatesManager {
 static let shared = SkippedUpdatesManager()
 var bundleIDs: Set<String> = []
 func reloadPreferences() { bundleIDs = Set(UserDefaults.standard.stringArray(forKey:"Feather.skippedUpdateBundleIDs") ?? []) }
}
enum AutoSignManager { enum Action: String, CaseIterable { case keep, sign, install; static let current = Self.keep } }
final class AppOffload {
 static let shared = AppOffload()
 func prune(keeping ids: Set<String>) {}
}
final class Download {
 var iconURL: URL?
 let id: String, url: URL, expectation: ImportExpectation?
 init(id: String, url: URL, appName: String?, appDescription: String?, expectation: ImportExpectation?) {
  self.id = id; self.url = url; self.expectation = expectation
 }
 var origin: AppOrigin?
 var action: AutoSignManager.Action?
}
struct PublicAcquisition: Equatable {}
enum PublicCatalog { static func acquisition(_ app: ASRepository.App, url: URL, version: String?, expectation: ImportExpectation?) -> PublicAcquisition? { nil } }
final class DownloadManager {
 static let shared = DownloadManager()
 var lastURL: URL?
 func startDownload(_ download: Download, privateSource:Bool, acquisition:PublicAcquisition?, matches:(Download)->Bool) -> Download {
  lastURL = download.url; return download
 }
}
'''

CHECKS = r'''
@main struct Check {
 @MainActor static func next(_ action: () -> Void) async -> [AppUpdate] {
  var subscription: AnyCancellable?
  let result: [AppUpdate] = await withCheckedContinuation { continuation in
   subscription = AppUpdateChecker.shared.$updates.dropFirst().first().sink { continuation.resume(returning: $0) }
   action()
  }
  subscription?.cancel()
  return result
 }
 @MainActor static func readAttempt(_ action: () -> Void) async {
  await withCheckedContinuation { continuation in
   Storage.shared.onRead = { continuation.resume() }
   action()
  }
 }
 static func repo(_ version: String, _ name: String, _ url: String, id: String = "source.app", sha256: String? = nil) throws -> ASRepository {
  var app = ["bundleIdentifier": id, "name": name, "version": version, "downloadURL": url, "iconURL": "https://example.invalid/icon.png", "sourceIdentifier": "untrusted-json"]
  app["sha256"] = sha256
  let json = ["name": name, "apps": [app]] as [String: Any]
  return try JSONDecoder().decode(ASRepository.self, from: JSONSerialization.data(withJSONObject: json))
 }
 @MainActor static func run() async throws {
  defer { Fixture.defaults.removePersistentDomain(forName: Fixture.defaultsName) }
  let storage = Storage.shared
  let origins = AppOrigins.shared
  let origin = AppOrigin(source: "A", appID: "source.app", name: "App A", version: "1.0")
  origins.set(origin, for: "imported")
  origins.set(origin, for: "incomplete")
  origins.set(origin, for: "orphan")
  storage.context.signed = [Signed("signed", "local.app", "0.5")]
  storage.context.imported = [Imported("imported", "local.app", "99.0"), Imported("incomplete", nil, nil)]
  let a = AltSource("A"), b = AltSource("B")
  let digest = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
  let repoA = try repo("2.0", "App A", "https://example.invalid/a.ipa", sha256:digest)
  let repoB = try repo("3.0", "App B", "https://example.invalid/b.ipa")
  let mirror = AltSource("Mirror")
  var mirrorRepo = try repo("1.0", "App A", "https://example.invalid/v1.ipa", sha256:digest)
  let v1 = try JSONDecoder().decode(ASRepository.App.Version.self, from:
   Data(#"{"version":"1.0","downloadURL":"https://example.invalid/v1.ipa","sha256":""}"#.utf8))
  let historical = try JSONDecoder().decode(ASRepository.App.Version.self, from:
   Data(#"{"version":"0.9","downloadURL":"https://example.invalid/archive.ipa","sha256":"e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"}"#.utf8))
  let latest = try JSONDecoder().decode(ASRepository.App.Version.self, from:
   Data(#"{"version":"2.0","downloadURL":"https://example.invalid/a.ipa","size":"18446744073709551615"}"#.utf8))
  mirrorRepo.apps[0].versions = [latest,v1,historical]
  let model = SourcesViewModel.shared
  let checker = AppUpdateChecker.shared
  check(repoA.apps[0].sourceIdentifier == nil && checker.origin(for: repoA.apps[0]) == nil,
        "untrusted JSON cannot assign provenance to an unattributed listing")
  var selected: ASRepository.App!
  await readAttempt {
   model.admit([a: repoA, mirror: mirrorRepo])
   selected = model.sources[a]!.apps[0]
   check(selected.uuid == repoA.apps[0].uuid, "source attribution preserves listing UUID")
   let immediate = DownloadManager.shared.startDownload(for: selected)
   check(immediate?.expectation?.sha256 == digest, "Repository app digest did not reach staged-byte verification")
   check(immediate?.origin == AppOrigin(source: "A", appID: "source.app", name: "App A", version: "2.0"),
         "download origin is available immediately before recomputation")
   let listing = model.sources[mirror]!.apps[0]
   let v2Download = DownloadManager.shared.startDownload(for: listing)
   check(v2Download?.url == latest.downloadURL && v2Download?.expectation?.sha256 == nil, "v2 inherited v1's app digest")
   let v1Download = DownloadManager.shared.startDownload(for: listing, version: v1)
   check(v1Download?.expectation?.sha256 == digest, "Historical v1 lost its matching app digest")
   let mirrored = DownloadManager.shared.startDownload(for: listing, version: historical, then: .install)
   let ipa = Fixture.root.appendingPathComponent("tampered.ipa")
   try! Data("abc".utf8).write(to: ipa)
   do {
    try ImportVerification.verifyBytes(ipa, expected:mirrored?.expectation?.sha256)
    check(false, "Historical version digest was not enforced")
   } catch let notice as VerificationNotice {
    check(notice.actual == digest && notice.expected.hasPrefix("e3b0c442"), "Wrong historical digest")
   } catch { check(false, "Unexpected read error") }
   let metadata = MetadataFixture(update:.init(best:.init(app:model.sources[mirror]!.apps[0]))).metadata
   check(metadata == ByteCountFormatter.string(fromByteCount:Int64.max, countStyle:.file), "Huge version size was not displayable")
   check(mirrored?.action == .install, "source download carries the selected post-import action")
   check(mirrored?.origin == AppOrigin(source: "Mirror", appID: "source.app", name: "App A", version: "0.9")
         && DownloadManager.shared.lastURL?.lastPathComponent == "archive.ipa",
         "identical listings retain exact source and requested version")
  }
  check(origins.all.count == 3, "unavailable database retains all origins")
  storage.context.unreadable = true
  storage.isReady = true
  let manual = ManualCheck()
  await manual.run()
  check(Toast.errorCount == 1 && !manual._isCheckingUpdates, "Failed library fetch left manual check pending or reported success")
  check(origins.all.count == 3, "partial fetch failure retains all origins")
  storage.context.unreadable = false
  let updates = await next { model.admit([a: repoA, b: repoB]) }
  check(origins.all["incomplete"] == origin && origins.all["orphan"] == nil,
        "prune retains persisted rows excluded from update eligibility")
  check(updates.count == 1, "same app groups signed and imported copies")
  SelfUpdateManager.shared.lastCheckFailed = true
  await manual.run()
  check(Toast.errorCount == 2 && !checker.lastCheckFailed, "Manual check ignored failed self-update feed")
  SelfUpdateManager.shared.lastCheckFailed = false
  AltSource.unreadable = true
  await manual.run()
  check(Toast.errorCount == 3 && !checker.lastCheckFailed, "Manual check reported success when the saved sources could not be fetched")
  AltSource.unreadable = false
  let update = updates[0]
  check(update.id == "local.app" && update.installedVersion == "1.0", "origin ID and version override tweaked metadata")
  check(Set(update.libraryUUIDs) == ["signed", "imported"], "group maps every library copy")
  check(update.best.sourceID == "B" && update.candidates.count == 2, "newest source wins")
  check(checker.update(for: storage.context.signed[0])?.id == "local.app", "library query resolves group")
  check(update.scoped(to: ["A"])?.best.sourceID == "A", "source-scoped updates")
  check(!checker.isAutomatic(update), "multiple sources require selection by default")
  let pinned = await next { checker.pin(source: "A", name: "App A", appID: "source.app", for: update.id) }
  check(pinned[0].best.sourceID == "A" && pinned[0].isPinned, "pin overrides newest source")
  check(checker.autoUpdate(pinned[0]) && DownloadManager.shared.lastURL?.lastPathComponent == "a.ipa", "automatic pinned download")
  let download = DownloadManager.shared.startDownload(for: selected)
  check(download?.origin == AppOrigin(source: "A", appID: "source.app", name: "App A", version: "2.0"), "download carries source origin")
  let noPinnedUpdate = await next { model.admit([a: try! repo("1.0", "App A", "https://example.invalid/a.ipa"), b: repoB]) }
  check(noPinnedUpdate.isEmpty, "up-to-date pinned source suppresses other sources")
  storage.savedSources = [a,b]
  let paused = await next { model.admit([b: repoB]) }
  check(paused.isEmpty && checker.activePin(for: update.id)?.source == "A", "unloaded pin must pause updates")
  storage.savedSources = [b]
  let fallback = await next { model.admit([b: repoB]) }
  check(fallback.count == 1 && !fallback[0].isPinned, "missing pinned source falls back")
  check(DownloadManager.shared.startDownload(for:selected) == nil, "retained detail cannot download after source eviction")
  let ignored = await next {
   SkippedUpdatesManager.shared.bundleIDs = ["source.app"]
   NotificationCenter.default.post(name: .skippedUpdatesChanged, object: nil)
  }
  check(ignored.isEmpty, "ignore recognizes original source ID")
  let replacement = try repo("4.0", "App A", "https://example.invalid/a.ipa")
  model.admit([a: replacement, b: repoB])
  check(model.sources[a]!.apps[0].uuid != selected.uuid, "refresh decodes a new listing value")
  let retained = DownloadManager.shared.startDownload(for: selected)
  check(retained?.origin == AppOrigin(source: "A", appID: "source.app", name: "App A", version: "2.0"),
        "old open route keeps original source and version after successful refresh")
  let retainedHistorical = DownloadManager.shared.startDownload(for: selected, version: historical)
  check(retainedHistorical == nil, "historical asset absent from the refreshed catalog is refused")
  check(checker.isCurrent(update.candidates.first { $0.sourceID == "A" }!), "update tap survives UUID churn for a live app and URL")
  model.admit([a: try! repo("4.0","App A","https://example.invalid/different.ipa")])
  check(DownloadManager.shared.startDownload(for:selected) == nil, "stable app ID does not authorize a removed asset URL")
  var noID = replacement
  noID.apps[0].id = nil
  model.admit([a:noID])
  let noIDApp = model.sources[a]!.apps[0]
  check(DownloadManager.shared.startDownload(for:noIDApp) != nil, "id-less listing works in its own snapshot")
  noID.apps[0].uuid = UUID()
  model.admit([a:noID])
  check(DownloadManager.shared.startDownload(for:noIDApp) == nil, "id-less listing cannot match a different UUID")
  let unidentified = AltSource(nil)
  model.admit([unidentified: repoA])
  check(checker.origin(for: model.sources[unidentified]!.apps[0]) == nil,
        "source without a trusted identifier leaves provenance absent")
  check(AppUpdateChecker.isNewerVersion("v1.3 (tweak 9.0)", than: "1.2"), "version numeric prefix")
  check(!AppUpdateChecker.isNewerVersion("1.2.0", than: "1.2"), "version zero padding")
  check(AppUpdateChecker.installedVersion(source: "Latest", bundle: "3.8") == "3.8", "version-less source")
  check(AppUpdateChecker.installedVersion(source: "8b6e503", bundle: "3.8") == "3.8" &&
        !AppUpdateChecker.isNewerVersion("8b6e503", than: "3.8"), "commit ID compared as a release")
  check(AppUpdateChecker.isNewerVersion("5.0b6", than: "5.0b5") &&
        !AppUpdateChecker.isNewerVersion("5.0b6", than: "5.0"), "beta ordering")
  let nightly = "github.com/example/test/actions"
  let builds = try repo("2026.12.31", "Nightly", "https://example.invalid/nightly", id: nightly)
  let row = Imported("nightly", "stable.id", "1")
  let entry = AppUpdateChecker.LibraryEntry(row, origins: ["nightly": .init(source: "GH", appID: nightly, name: nil, version: "2026.12.30")])!
  let feed = AppUpdateChecker.SourceSnapshot(id: "GH", name: "Nightlies", repository: builds)
  let available = AppUpdateChecker._compute(.init(sources: [feed], library: [entry], ignored: [], pins: [:]))
  check(available.updates.first?.id == nightly, "nightly dates must not compare with stable releases")
  let skipped = AppUpdateChecker._compute(.init(sources: [feed], library: [entry], ignored: [nightly], pins: [:]))
  check(skipped.updates.isEmpty, "nightly skip")
  let blank = try repo("1", " \n ", "https://example.invalid/blank", id: "bundle.fallback")
  check(blank.apps[0].currentName == "bundle.fallback", "blank names use bundle ID")
  let favorites = SourceCollections.shared
  favorites.toggleFavorite(a)
  check(favorites.isFavorite(a) && !favorites.isFavorite(b), "favorites distinguish source identity")
  favorites.toggleFavorite(a)
  check(!favorites.isFavorite(a), "favorite toggle removes persisted identity")
  origins.copy(from: "imported", to: "signed")
  let disk = try JSONDecoder().decode([String: AppOrigin].self, from: Data(contentsOf: Fixture.root.appendingPathComponent("AppOrigins.json")))
  check(disk["signed"] == origin && disk["incomplete"] == origin && disk["orphan"] == nil, "origin copy and prune persist atomically")
  print("PASS: grouped updates and pins; immediate and retained-route origins; distinct sources and exact versions; nil/untrusted provenance; DB preservation; favorites; names")
 }
 static func main() {
  DispatchQueue.global().asyncAfter(deadline: .now() + 20) { print("FAIL: update event deadline"); exit(1) }
  Task { @MainActor in
   do { try await run(); exit(0) }
   catch { print("FAIL: \(error)"); exit(1) }
  }
  RunLoop.main.run()
 }
}
'''


def network_sources():
    return [production("NimbleKit/Sources/NimbleJSON/AuthRedirectPolicy.swift"),
            production("RyukSign/Backend/GitHub/SourceURLPolicy.swift"),
            production("RyukSign/Backend/GitHub/PremiumOrigin.swift"),
            production("RyukSign/Backend/GitHub/RepositoryAuth.swift", ("NimbleJSON",))]


def test_source_updates():
    checker = production("RyukSign/Backend/Observable/AppUpdateChecker.swift", ("AltSourceKit", "CoreData"))
    origins = production("RyukSign/Backend/Storage/AppOrigins.swift").replace(
        "URL.applicationSupportDirectory", "Fixture.root")
    favorites = update_dependencies()
    manager = production("RyukSign/Backend/Observable/DownloadManager.swift")
    source_download = manager[manager.index("// MARK: - Source Apps"):]
    model = production("RyukSign/Views/Sources/SourcesViewModel.swift")
    attribution = "\n".join([declaration(model,"static func listing("),declaration(model,"@MainActor func hasLiveListing("),
                             declaration(model,"@MainActor func requiresFreshDownload("),"@MainActor\n" + declaration(model,"\tprivate func repository(")])
    stubs = STUBS.replace("// PRODUCTION_SOURCE_ATTRIBUTION", attribution)
    library = production("RyukSign/Views/Library/LibraryView.swift")
    manual = '''
extension AltSource {
 static var unreadable = false
 static func fetchRequest() -> AltSource.Type { Self.self }
}
extension Context {
 func fetch(_ request: AltSource.Type) throws -> [AltSource] {
  if AltSource.unreadable { throw NSError(domain: "UnreadableSources", code: 1) }
  return Array(SourcesViewModel.shared.sources.keys)
 }
}
extension SourcesViewModel {
 var failedSources: Set<AltSource> { [] }
 func fetchSources(_ selected: [AltSource], refresh: Bool) async { let current = sources; sources = current }
}
final class SelfUpdateManager {
 static let shared = SelfUpdateManager(); var lastCheckFailed = false; var available: String?; func check() async {}
}
enum Toast {
 static var errorCount = 0; static func error(_ message: String) { errorCount += 1 }
 static func success(_ message: String) {}; static func info(_ message: String, systemImage: String) {}
}
extension String { static func localized(_ key: String, arguments: CVarArg...) -> String { key } }
@MainActor final class ManualCheck {
 let _updateChecker = AppUpdateChecker.shared, _selfUpdater = SelfUpdateManager.shared
 var _isCheckingUpdates = false
 func run() async { await _checkForUpdates() }
''' + declaration(library, 'private func _checkForUpdates()') + '\n}\n' + declaration(library, 'private final class UpdatePassObserver')
    metadata = '''
struct MetadataFixture {
 struct Update { struct Candidate { let app: ASRepository.App }; let best: Candidate }
 let update: Update
 var metadata: String? { _metadata }
''' + declaration(production("RyukSign/Views/Library/LibraryCellView.swift"), "private var _metadata:") + '\n}'
    program = "\n".join([SUPPORT, repository(), production("RyukSign/Utilities/ImportVerification.swift"), stubs, origins, favorites, checker, source_download, manual, metadata,
                         *network_sources(), production("NimbleKit/Sources/NimbleJSON/NBFetchService.swift"),
                         production("RyukSign/Backend/GitHub/GitHubSources.swift"),
                         production("RyukSign/Backend/GitHub/GitHubClient.swift", ("NimbleJSON",)), CHECKS])
    program = program.replace("UserDefaults.standard", "Fixture.defaults")
    with tempfile.TemporaryDirectory(prefix="ryuksign-source-updates-") as directory:
        work = Path(directory)
        env = dict(os.environ, CLANG_MODULE_CACHE_PATH=str(work / "modules"),
                   CFFIXED_USER_HOME=str(work), PYTHONDONTWRITEBYTECODE="1")
        (work / "check.swift").write_text(program)
        subprocess.run(["swiftc", "-swift-version", "5", "-parse-as-library",
                        "-module-cache-path", str(work / "modules"), str(work / "check.swift"),
                        "-o", str(work / "check")], check=True, env=env, timeout=90)
        subprocess.run([str(work / "check"), str(work)], check=True, env=env, timeout=25)


if __name__ == "__main__":
    test_source_updates()
