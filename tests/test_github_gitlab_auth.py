"""Compile the app's Swift transport, Keychain client, source loader and release matcher.

Only OS boundaries (URL loading, Keychain and the iOS-only storage/UI types) are
substituted. No developer Keychain, provider account or external network is used.
"""
from pathlib import Path
from test_source_updates import declaration, production, repository, STUBS, update_dependencies
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from threading import Thread
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
KIT = ROOT / "NimbleKit/Sources/NimbleJSON"
APP = ROOT / "RyukSign/Backend/GitHub"
download_model = production("RyukSign/Backend/Observable/Download.swift")

def github_catalog(include_learning=False):
    source = production("RyukSign/Utilities/GitHub/GitHubSource.swift")
    dependencies = update_dependencies()
    if include_learning:
        info = production("RyukSign/Utilities/GitHub/GitHubAppInfo.swift", ("AltSourceKit",))
        info = info.replace("URL.applicationSupportDirectory", "URL(fileURLWithPath:CommandLine.arguments[1])")
        info = info.replace("URL.cachesDirectory", 'URL(fileURLWithPath:CommandLine.arguments[1]).appendingPathComponent("Caches")')
        dependencies = dependencies.replace(declaration(dependencies, "enum GitHubAppInfo {"), info)
    return "\n".join([
        dependencies,
        source[source.index("// MARK: - Responses"):source.index("extension ASRepository.App {")],
        production("RyukSign/Utilities/GitHub/GitHubBuild.swift"),
        "" if include_learning else "extension GitHubAppInfo { static func applyIcons(to repo:ASRepository)->ASRepository {repo} }",
        "enum MarkdownView { static func plainText(_ text:String)->String {text} }",
        "enum FileLogger { static func error(_ text:String,category:String) {} }",
    ])

BOUNDARIES = r'''
import Combine
import Foundation
import Security
import OSLog
public struct Color: Codable, Hashable, Sendable {}
extension String {
 static func localized(_ value: String, arguments: CVarArg...) -> String { String(format: value, arguments: arguments) }
}
enum Keychain {
 static var failUpdate = false
 static var items: [String: [String: Any]] = [:]
 static func key(_ query: CFDictionary) -> String {
  let q = query as NSDictionary
  precondition(q[kSecClass] as? String == kSecClassGenericPassword as String &&
    q[kSecAttrAccount] as? String == ((q[kSecAttrService] as? String)?.hasPrefix("RyukSign.premiumAuthority.") == true ? "registry.v2" : "token"))
  return q[kSecAttrService] as! String
 }
 static func SecItemUpdate(_ q: CFDictionary, _ values: CFDictionary) -> OSStatus {
  if failUpdate { return errSecInteractionNotAllowed }
  guard items[key(q)] != nil else { return errSecItemNotFound }
  items[key(q)]!.merge(values as! [String: Any]) { _, new in new }; return errSecSuccess
 }
 static func SecItemAdd(_ q: CFDictionary, _ result: UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus {
  items[key(q)] = q as? [String: Any]; return errSecSuccess
 }
 static func SecItemCopyMatching(_ q: CFDictionary, _ result: UnsafeMutablePointer<CFTypeRef?>) -> OSStatus {
  guard let bytes = items[key(q)]?[kSecValueData as String] as? Data else { return errSecItemNotFound }
  result.pointee = bytes as CFData; return errSecSuccess
 }
 static func SecItemDelete(_ q: CFDictionary) -> OSStatus { items[key(q)] = nil; return errSecSuccess }
}
final class Wire: URLProtocol {
 final class Gate {
  let (entered,signal) = AsyncStream<Void>.makeStream()
  private let lock = NSLock(); private var action:(()->Void)?
  func hold(_ deliver:@escaping ()->Void) { lock.withLock {action=deliver}; signal.yield(()); signal.finish() }
  func open() { let send = lock.withLock { defer {action=nil}; return action }; send?() }
 }
 static var gates = [URL:Gate]()
 static var assetLocation = "https://cdn.example/asset?signature=test"
 static var denied: [URL: Int] = [:]
 static var deniedWhenAuthorized: [URL: Int] = [:]
 static var privateRaw: URL?
 static var publicSources: Set<URL> = []
 struct Reply { let status: Int; var headers: [String:String] = [:]; var body = ""; var error: URLError.Code?; var responseURL:URL?; var redirect:URL? }
 static var replies = [URL:[Reply]]()
 static let lock = NSLock()
 static var requests = [URLRequest]()
 static func takeRequests() -> [URLRequest] { lock.withLock { defer { requests = [] }; return requests } }
 static func intercept(_ config: URLSessionConfiguration) -> URLSessionConfiguration {
  config.protocolClasses = [Wire.self]; return config
 }
 static var configuration: URLSessionConfiguration { intercept(.ephemeral) }
 override class func canInit(with request: URLRequest) -> Bool { true }
 override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
 override func startLoading() {
  let url = request.url!
  Self.lock.withLock { Self.requests.append(request) }
  let status: Int, body: String, headers: [String: String]
  let authorized = DownloadTransport.hasCredentials(request)
  var responseURL = url
  if let step = Self.lock.withLock({ () -> Reply? in
    guard Self.replies[url]?.isEmpty == false else { return nil }; return Self.replies[url]!.removeFirst()
  }) {
   if let e = step.error { client!.urlProtocol(self,didFailWithError:URLError(e)); return }
   if let redirect = step.redirect {
    let response = HTTPURLResponse(url:url,statusCode:step.status,httpVersion:nil,headerFields:["Location":redirect.absoluteString])!
    let deliver = { [self] in client!.urlProtocol(self,wasRedirectedTo:URLRequest(url:redirect),redirectResponse:response) }
    if let gate = Self.lock.withLock({ Self.gates.removeValue(forKey:url) }) {gate.hold(deliver)} else {deliver()}
    return
   }
   status = step.status; headers = step.headers; body = step.body
   responseURL = step.responseURL ?? url
  } else if let denied = Self.denied[url] ?? (authorized ? Self.deniedWhenAuthorized[url] : nil) {
   status = denied; body = ""; headers = [:]
  } else if url.path.hasSuffix("/releases") {
   status = 200; body = #"[{"id":5,"tag_name":"v2","draft":false,"prerelease":false,"assets":[{"id":9,"name":"App.ipa","size":500,"updated_at":"2026-07-25T12:00:00Z","url":"https://api.github.com/repos/owner/app/releases/assets/9","browser_download_url":"https://github.com/owner/app/releases/download/v2/App.ipa"}]}]"#; headers = [:]
  } else if url == Self.privateRaw {
   status = authorized ? 200 : 404; body = #"{"apps":[{"iconURL":"https://icons.example/app"}],"name":"private branch"}"#; headers = [:]
  } else if url.host == "api.github.com" && url.path.contains("/contents/") && request.value(forHTTPHeaderField:"Accept") != "application/vnd.github.raw+json" {
   status = 200; body = #"{"encoding":"base64","content":"AA=="}"#; headers = [:]
  } else if Self.publicSources.contains(url) {
   status = 200; body = #"{"apps":[{"bundleIdentifier":"fixture.app","downloadURL":"https://cdn.example/app.ipa","iconURL":"https://icons.example/app"}],"name":"Public catalog","identifier":"public.id","iconURL":"https://icons.example/catalog.png"}"#; headers = [:]
  } else if url.path.contains("/downloads/") || url.path.contains("/releases/assets/") || url.path.contains("/releases/download/") {
   status = 302; body = ""; headers = ["Location": Self.assetLocation]
  } else if url.path == "/repos/a/b" && authorized {
   status = 200; body = "{}"; headers = [:]
  } else if url.path.hasSuffix("/releases/tags/v1") {
   status = 200; body = #"{"id":4,"tag_name":"v1","draft":false,"prerelease":false,"assets":[{"id":7,"name":"App.ipa"}]}"#; headers = [:]
  } else if request.value(forHTTPHeaderField: "PRIVATE-TOKEN") == "gl-test" {
   status = 200; body = #"{"apps":[{"bundleIdentifier":"fixture.app","downloadURL":"https://cdn.example/app.ipa","iconURL":"https://icons.example/app"}],"name":"private catalog"}"#; headers = [:]
  } else { status = 403; body = ""; headers = [:] }
  let deliver = { [self] in
   client!.urlProtocol(self, didReceive: HTTPURLResponse(url: responseURL, statusCode: status, httpVersion: nil, headerFields: headers)!, cacheStoragePolicy: .notAllowed)
   client!.urlProtocol(self, didLoad: Data(body.utf8))
   client!.urlProtocolDidFinishLoading(self)
  }
  if let gate = Self.lock.withLock({ Self.gates.removeValue(forKey:url) }) {gate.hold(deliver)} else {deliver()}
 }
 override func stopLoading() {}
}
enum RyukSignAPI {
 static var isPremium = false
 static let deviceUUID: String? = "premium-test"
 static func isPremiumSource(_ url: URL) -> Bool { PremiumAuthority.contains(url) }
 static func authHeaders(for url: URL) -> [String: String] { ["ryukSignUUID": "premium-test", "Cache-Control": "no-store"] }
 static func catalogURL(for url: URL) -> URL { url }
 static func applyAuthHeaders(to request: inout URLRequest) { request.setValue("premium-test", forHTTPHeaderField:"ryukSignUUID") }
}
final class AltSource: NSObject {
 let sourceURL: URL?; let name: String? = nil; let identifier: String?; let iconURL: URL? = nil
 init(_ url: URL) { sourceURL = url; identifier = GitHubSource(url)?.id ?? "fixture" }
}
typealias FetchedResults<T> = ContiguousArray<T>
final class Storage: ObservableObject {
 static let shared = Storage(); var rows = [AltSource](); func getSources() -> [AltSource] { rows }
 @Published var isReady = true
 let context = Context()
 func getAllApps()->[AppInfoPresentable] {context.imported as [Row] + context.signed as [Row]}
 func requireReady() throws {}
 func app(withUuid uuid:String)->AppInfoPresentable? {context.imported.first { $0.uuid == uuid }}
 func getAppDirectory(for app:AppInfoPresentable)->URL? {URL(fileURLWithPath:CommandLine.arguments[1])}
 var saved: [String: (URL, ASRepository)] = [:]
 func activateSources(_ repos:[URL:ASRepository],catalogs:[URL],generation:UInt64,operationToken:UUID) throws {
  try saveFixture(.activate(catalogs,generation:generation,operationToken:operationToken),witnesses:Set(catalogs.compactMap {PremiumOrigin($0)?.key}))
 }
 func sourceExists(_ id: String) -> Bool { saved[id] != nil }
 func addSource(_ url: URL, repository: ASRepository, id: String, completion: (Error?) -> Void) {
  saved[id] = (url,repository); completion(nil)
 }
}
enum Toast { enum Duration { case sticky }; static func error(_ text: String, duration: Duration) {} }
let defaultsName = "RyukSign.source-fixture." + UUID().uuidString
let fixtureDefaults = UserDefaults(suiteName:defaultsName)!
final class PremiumManager: ObservableObject { static let shared = PremiumManager(); @Published var isActive = true }
final class BackgroundTaskManager {
 init(taskName: String, expirationTitle: String, expirationBody: String) {}; func start() {}; func stop() {}
}
enum SourceCache {
 static let isEnabled = true
 static var reads = 0, writes = 0
 static func data(for url: URL) -> (data: Data, date: Date)? { reads += 1; return nil }
 static func store(_ data: Data, for url: URL) { writes += 1 }
 static func isStale(_ date: Date) -> Bool { false }
}
extension Logger { static let misc = Logger(subsystem: "Fixture", category: "test") }
final class NetworkLog {
 static let shared = NetworkLog()
 private let lock = NSLock()
 private var log = [String]()
 var messages: [String] { lock.withLock { log } }
 func error(_ message: String) { lock.withLock { log.append(message) } }
 func debug(_ message: String) { lock.withLock { log.append(message) } }
}
struct PublicAcquisition: Equatable {
 func completed(with path:[URL]?)->Self? {path == nil ? nil : self}
}
struct RecordIcons {
 let directory:URL, queue:DispatchQueue
 func url(for key:String)->URL {directory.appendingPathComponent(key + ".png")}
 func save(from bundle:URL,for key:String,then update:()->Void) {
  try! FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
  try! Data("icon".utf8).write(to:url(for:key))
  update()
 }
 func removeAll() {try? FileManager.default.removeItem(at:directory)}
}
struct PublicCatalog {
 static func committed() throws -> Self { Self() }
 func publicPath(_ path:[URL]) -> Bool { path.allSatisfy { $0.scheme == "https" && $0.host != "denied.example" && $0.query == nil && $0.fragment == nil && !SourceURLPolicy.unsafe($0) } }
 func verifies(_ row: AltSource, repository: ASRepository, path: [URL]) -> Bool {
  path.first == row.sourceURL && publicPath(path)
 }
 static func acquisition(_ app: ASRepository.App, url: URL, version: String?, expectation: ImportExpectation?) -> PublicAcquisition? { nil }
}
final class Download {
''' + download_model[download_model.index("private var pendingProgress:"):download_model.index("/// Owned by this Download instance")] + r'''
 var iconURL:URL?
 var isPausedByUser = false, canPause = true
 var note:String?, retries=0, bytesWhenLost:Int64=0, repositoryGeneration:UUID?
 var acquisition:PublicAcquisition?
 var assetTrace:CatalogRedirectTrace?, completedAssetPath:[URL]?
 let lifecycle = NSRecursiveLock(), resumeID = UUID()
 var importTask:Task<Void,Never>?
 var premiumAttempt:PremiumAuthority.AttemptKind?
 let id: String, expectation: ImportExpectation?
 var url: URL
 init(id:String = "fixture", url:URL = URL(string:"https://gitlab.com/file")!, appName:String? = nil,
      appDescription:String? = nil, expectation:ImportExpectation? = nil) {
  self.id = id; self.url = url; self.expectation = expectation
 }
 var browserDownloadURL:URL?, nextRequests:RepositoryRequests?, resumedRequests:RepositoryRequests?, resumedReleaseLookup:RepositoryRequests?, preparation:Task<Void,Never>?
 var progress = 0.0, bytesDownloaded:Int64=0, totalBytes:Int64=0, unpackageProgress=0.0
 func stageFile(at location:URL,suggestedFilename:String?) throws -> URL { location }
 func removeStagedFiles() {}
 var origin: AppOrigin?
 var action: AutoSignManager.Action?
 var isPaused = false, isActive = true
 let fileName = "test.ipa"
 var isCancelled = false, freshOnResume = false, resumeClosed = false
 var task: URLSessionDownloadTask?
}
final class UNUserNotificationCenter {static func current()->UNUserNotificationCenter { .init() };func removeDeliveredNotifications(withIdentifiers:[String]){}}
final class AssetChallengeSender:NSObject, URLAuthenticationChallengeSender {
 func use(_ credential:URLCredential,for challenge:URLAuthenticationChallenge) {}
 func continueWithoutCredential(for challenge:URLAuthenticationChallenge) {}
 func cancel(_ challenge:URLAuthenticationChallenge) {}
}
enum DownloadManager {static let shared = DelegateBoundary()}
enum DownloadAlert {case problem}
struct AppOffload {
 static let shared = Self()
 func prune(keeping ids:Set<String>) {}
}
struct UserAgentSettings {
 static let shared = Self()
 static func validated(_ value:String?) -> String? { value }
 static func value(forSource id:String?) -> String? { nil }
 func setOverride(_ value:String?, for id:String) {}
}
enum ComputeClock {
 static let lock = NSLock()
 static var armed: Wire.Gate?
 static func afterComputation() async {
  let gate = lock.withLock {defer {armed=nil}; return armed}
  if let gate { await withCheckedContinuation { done in gate.hold { done.resume() } } }
 }
}

final class PauseDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
 let onResumeData: (Data?) -> Void
 var stopping = false
 init(_ onResumeData: @escaping (Data?) -> Void) { self.onResumeData = onResumeData }
 func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
  guard !stopping, totalBytesWritten == 65536 else { return }; stopping = true
  let result = onResumeData
  downloadTask.cancel { result($0) }
 }
 func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
  Check.check(false,"initial HTTP download must pause before completion")
 }
 func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
  if !stopping { Check.check(false,"HTTP transfer failed before pause: \(String(describing:error))") }
 }
}
'''

CHECKS = r'''
@main struct Check {
 static func check(_ ok: Bool, _ description: String) {
  guard ok else { print("FAIL: " + description); exit(1) }
 }
 @MainActor static func main() async throws {
  PremiumAuthority.installationFile = URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent("installation/id")
  defer { fixtureDefaults.removePersistentDomain(forName:defaultsName) }
  let gh = RepositoryProvider.github, gl = RepositoryProvider.gitlab
  try gh.setToken("gh-test"); try gl.setToken("gl-test")
  for name in ["RyukSign.github","RyukSign.gitlab"] {
   check(Keychain.items[name]?[kSecAttrAccessible as String] as? String == kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String, "device-only Keychain accessibility")
  }
  func url(_ text: String) -> URL { URL(string: text)! }
  let before = try RepositoryProvider.gitHubCredentials()
  let second = GitHubToken(name:"other",value:"gh-other")
  Keychain.failUpdate = true
  do { try RepositoryProvider.editGitHub { $0.tokens.append(second) }; check(false,"failed upgrade acknowledged") }
  catch RepositoryError.keychain(errSecInteractionNotAllowed) {}
  Keychain.failUpdate = false
  check(try RepositoryProvider.gitHubCredentials().tokens == before.tokens && gh.token == "gh-test","failed migration preserves legacy item")
  try RepositoryProvider.editGitHub { $0.tokens.append(second) }
  let previousGeneration = RepositoryProvider.generation, previousEpoch = try CredentialEpoch.read()
  try RepositoryProvider.editGitHub { $0.sources["github.com/owner/app"] = second.id }
  check(try RepositoryProvider.gitHubCredentials().tokens == before.tokens + [second] && gh.token == "gh-test" &&
        RepositoryProvider.generation != previousGeneration && (try CredentialEpoch.read()) > previousEpoch,"atomic migration and assignment epoch")
  let chosenURL = url("https://api.github.com/repos/Owner/App/releases")
  let chosen = try RepositoryProvider.requests(for:chosenURL)
  let unrelated = try RepositoryProvider.request(url("https://api.github.com/repos/owner/else"))
  check(chosen.primary.request.value(forHTTPHeaderField:"Authorization") == "Bearer gh-other" &&
        unrelated.value(forHTTPHeaderField:"Authorization") == "Bearer gh-test","repository choice and default")
  let renamed = url("https://api.github.com/repositories/123/releases")
  let redirected = CatalogRedirectTrace(chosen.primary)
  let probeTask = URLSession.shared.dataTask(with:chosen.primary.request)
  for (from,to,credential) in [(chosenURL,renamed,"Bearer gh-other"),(renamed,url("https://cdn.example/next"),nil)] as [(URL,URL,String?)] {
   redirected.urlSession(URLSession.shared,task:probeTask,willPerformHTTPRedirection:HTTPURLResponse(url:from,statusCode:301,httpVersion:nil,headerFields:nil)!,
                         newRequest:URLRequest(url:to)) { check($0?.url == to && $0?.value(forHTTPHeaderField:"Authorization") == credential,"rename redirect isolated to provider") }
  }
  Wire.replies = [chosenURL:[.init(status:404),.init(status:404),.init(status:200,body:"[]")]]
  _ = try await chosen.fetch([GitHubRelease].self)
  check(Wire.takeRequests().map { $0.value(forHTTPHeaderField:"Authorization") } == ["Bearer gh-other","Bearer gh-test",nil],"bounded 404 fallback")
  Wire.replies = [chosenURL:[.init(status:403,headers:["X-RateLimit-Remaining":"0"])]]
  do { _ = try await chosen.fetch([GitHubRelease].self);check(false,"rate limit bypassed") }
  catch let failure as RepositoryRequests.Failure {check((failure.cause as? NBHTTPFailure)?.rateLimited == true && Wire.takeRequests().count == 1,"rate limit stops fallback")}
  let learned = Download(url:chosenURL), learnedID = "github.com/owner/app"
  let legacyKey = "RyukSign.gitHubAppIdentifiers", legacyHash = learnedID.sha256()!
  let learningRoot = URL(fileURLWithPath:CommandLine.arguments[1])
  let legacyIcons = learningRoot.appendingPathComponent("GitHubIcons")
  fixtureDefaults.set([legacyHash:"private.legacy.app"],forKey:legacyKey)
  try FileManager.default.createDirectory(at:legacyIcons,withIntermediateDirectories:true)
  try Data("private".utf8).write(to:legacyIcons.appendingPathComponent(legacyHash + ".png"))
  try Data("other".utf8).write(to:legacyIcons.appendingPathComponent("another.png"))
  GitHubAppInfo.migrateIfNeeded()
  check(fixtureDefaults.object(forKey:legacyKey) == nil && !FileManager.default.fileExists(atPath:legacyIcons.path) &&
        GitHubAppInfo.identifier(for:learnedID) == nil && GitHubAppInfo.icon(for:learnedID) == nil,
        "legacy identifiers and entire mixed-provenance icon directory must be purged")
  learned.origin = AppOrigin(source:learnedID,appID:learnedID,name:"Example",version:"1")
  learned.repositoryGeneration = RepositoryProvider.generation
  let privateCopy = Imported("learned","private.example.app","1")
  Storage.shared.context.imported = [privateCopy]
  GitHubAppInfo.learn(from:privateCopy,download:learned)
  check(GitHubAppInfo.identifier(for:learnedID) == "private.example.app" && GitHubAppInfo.sessionApp(for:learnedID)?.uuid == "learned",
        "private app identity and icon reference available in memory")
  check(fixtureDefaults.object(forKey:legacyKey) == nil && fixtureDefaults.object(forKey:"RyukSign.publicGitHubAppIdentifiers") == nil &&
        GitHubAppInfo.icon(for:learnedID) == nil,
        "private app identifier and icon did not reach disk")
  try RepositoryProvider.editGitHub { $0.tokens.removeLast(); $0.sources.removeAll() }
  check(GitHubAppInfo.identifier(for:learnedID) == nil && GitHubAppInfo.sessionApp(for:learnedID) == nil,"credential mutation evicts learned app")
  GitHubAppInfo.learn(from:privateCopy,download:learned)
  check(GitHubAppInfo.identifier(for:learnedID) == nil,"stale import cannot relearn after token change")
  learned.repositoryGeneration = RepositoryProvider.generation
  GitHubAppInfo.learn(from:privateCopy,download:learned)
  GitHubAppInfo.reset()
  check(GitHubAppInfo.identifier(for:learnedID) == nil && GitHubAppInfo.sessionApp(for:learnedID) == nil,"reset evicts private app")
  learned.acquisition = PublicAcquisition()
  learned.completedAssetPath = [chosenURL]
  let publicCopy = Imported("public","public.example.app","1")
  GitHubAppInfo.learn(from:publicCopy,download:learned)
  GitHubAppInfo.migrateIfNeeded()
  check(GitHubAppInfo.identifier(for:learnedID) == "public.example.app" &&
        GitHubAppInfo.icon(for:learnedID)?.deletingLastPathComponent().deletingLastPathComponent().path == learningRoot.appendingPathComponent("Caches").path,
        "repeated migration preserves verified identifiers and non-backed-up icons")
  GitHubAppInfo.reset()
  Storage.shared.context.imported = []
  let premiumFile = url("https://premium.example/file.ipa")
  try Storage.shared.grantFixture([premiumFile])
  let item = Keychain.items[PremiumAuthority.key]
  Keychain.items["RyukSign.premiumAuthority.v1"] = item
  Keychain.items[PremiumAuthority.key] = nil
  check(!PremiumAuthority.contains(premiumFile) && PremiumAuthority.roster.isEmpty,"surviving v1 registry granted authority")
  try PremiumAuthority.clear()
  check(Keychain.items["RyukSign.premiumAuthority.v1"] != nil,"clear targeted wrong namespace")
  try Storage.shared.grantFixture([premiumFile])
  check(item?[kSecAttrAccessible as String] as? String == kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String &&
    item?[kSecAttrSynchronizable as String] as? Bool == false,"premium registry is not transferable")
  let lab = url("https://gitlab.com/team/sub/app/-/raw/main/apps/catalog.json")
  let auth = try RepositoryProvider.request(lab)
  check(auth.url!.absoluteString == "https://gitlab.com/api/v4/projects/team%2Fsub%2Fapp/repository/files/apps%2Fcatalog.json/raw?ref=main" &&
        auth.value(forHTTPHeaderField:"PRIVATE-TOKEN") == "gl-test" && auth.value(forHTTPHeaderField:"Authorization") == nil, "GitLab raw file authorization")
  for text in ["https://API.github.com/repos/a/b", "https://raw.githubusercontent.com/a/b/main/index.json"] {
   let request = try RepositoryProvider.request(url(text))
   check(request.value(forHTTPHeaderField:"Authorization") == "Bearer gh-test" && request.value(forHTTPHeaderField:"PRIVATE-TOKEN") == nil, "GitHub access")
  }
  for text in ["http://api.github.com/test","https://api.github.com.evil.test/test","https://a.gitlab.com/path",
               "https://gitlab.com:444/test","http://gitlab.com/test","https://userinfo@api.github.com/path","https://github.com/a/b"] {
   let request = try RepositoryProvider.request(url(text))
   check(request.value(forHTTPHeaderField:"Authorization") == nil && request.value(forHTTPHeaderField:"PRIVATE-TOKEN") == nil, "exact public origin")
  }
  for text in ["https://gitlab.com/a/b/-/raw/ref/%2e%2e/file","https://raw.githubusercontent.com/a/b/main/%2e%2e",
               "https://github.com/a/b/blob/main/%252e%252e/x","https://gitlab.com/g/p/-/releases/../downloads/a",
               "https://api.github.com/repos/%2e%2e/a","https://api.github.com/a/%5c/b","https://api.github.com/a/%00/b",
               "https://gitlab.com/api/v4/projects/a%2F..%2Fb/files","https://gitlab.com/api/v4/%2e/projects"] {
   do { _ = try RepositoryProvider.request(url(text)); check(false, "traversal refused") } catch RepositoryError.invalidURL {}
  }
  for text in ["https://cdn.example/file?secret=1","https://gitlab.com:8443/file","https://api.github.com/different"] {
   let sent = DownloadTransport.redirectRequest(auth, target: url(text))
   check(sent != nil && sent?.value(forHTTPHeaderField:"PRIVATE-TOKEN") == nil, "cross-origin private token stripped")
  }
  let api = try RepositoryProvider.request(url("https://api.github.com/a"))
  let cdn = DownloadTransport.redirectRequest(api, target: url("https://release-assets.githubusercontent.com/file"))!
  check(cdn.value(forHTTPHeaderField:"Authorization") == nil, "CDN bearer stripped")
  check(DownloadTransport.redirectRequest(cdn, target: api.url!)?.value(forHTTPHeaderField:"Authorization") == nil, "no credential resurrection")
  check(DownloadTransport.redirectRequest(auth, target: url("https://GITLAB.com:443/file"))?.value(forHTTPHeaderField:"PRIVATE-TOKEN") == "gl-test", "same effective origin")
  check(DownloadTransport.redirectRequest(auth, target: url("http://gitlab.com/file")) == nil, "downgrade rejected")
  var redemption = URLRequest(url:url("https://premium.example/redeem"))
  redemption.setValue("fixture-key",forHTTPHeaderField:"X-API-Key")
  let offsite = DownloadTransport.redirectRequest(redemption,target:url("https://cdn.example/redeem"))
  check(offsite != nil && offsite?.value(forHTTPHeaderField:"X-API-Key") == nil && DownloadTransport.sensitive(redemption),"redemption key is sensitive and stripped on origin change")
  check(DownloadTransport.redirectRequest(redemption,target:url("https://PREMIUM.example:443/verify"))?.value(forHTTPHeaderField:"X-API-Key") == "fixture-key","same-origin redemption keeps API key")
  let foreground = URLSession(configuration:.ephemeral), background = URLSession(configuration:.ephemeral)
  let redirect = DelegateBoundary(), redirectTask = foreground.downloadTask(with:auth)
  redirect.owner.task = redirectTask
  let response = HTTPURLResponse(url:auth.url!,statusCode:302,httpVersion:nil,headerFields:nil)!
  var proposed = auth; proposed.url = url("https://cdn.example/asset")
  redirect.urlSession(foreground,task:redirectTask,willPerformHTTPRedirection:response,newRequest:proposed) {
   check($0 != nil && $0?.value(forHTTPHeaderField:"PRIVATE-TOKEN") == nil,"download delegate strips credentials")
  }
  proposed.url = url("http://gitlab.com/asset")
  redirect.urlSession(foreground,task:redirectTask,willPerformHTTPRedirection:response,newRequest:proposed) { check($0 == nil,"delegate refuses downgrade") }
  check(redirect.owner.freshOnResume && redirect.owner.isCancelled,"delegate discards downgraded download")
  let unsafe = url("https://premium.example/file.ipa?token=fixture")
  check(try await DownloadTransport.resolve(unsafe).request.value(forHTTPHeaderField:"ryukSignUUID") == nil,
        "download on a registered origin with embedded credentials received identity")
  do { _ = try SourcesViewModel.sourceRequests(unsafe); check(false,"credential-bearing catalog request created") }
  catch RepositoryError.embeddedCredentials {}
  let transport = try await DownloadTransport.resolve(premiumFile)
  let active = transport.request
  let boundary = DelegateBoundary(), heldPremium = Wire.Gate()
  Wire.gates[premiumFile] = heldPremium
  boundary.owner.url = premiumFile
  boundary.startTransfer(boundary.owner)
  for await _ in heldPremium.entered {break}
  let premiumRedirectTask = boundary.owner.task!
  var next = active
  next.url = url("https://premium.example/next")
  check(AuthRedirectPolicy.redirected(from:premiumFile,to:next)?.value(forHTTPHeaderField:"ryukSignUUID") == nil,"missing redirect policy retained identity")
  let hop = HTTPURLResponse(url:premiumFile,statusCode:302,httpVersion:nil,headerFields:nil)!
  boundary.urlSession(foreground,task:premiumRedirectTask,willPerformHTTPRedirection:hop,newRequest:next) {
   check($0?.value(forHTTPHeaderField:"ryukSignUUID") == "premium-test","authorized same-origin foreground hop")
  }
  try Storage.shared.revokeFixture(premiumFile)
  try Storage.shared.grantFixture([premiumFile])
  boundary.urlSession(foreground,task:premiumRedirectTask,willPerformHTTPRedirection:hop,newRequest:next) {
   check($0?.url == next.url && $0?.value(forHTTPHeaderField:"ryukSignUUID") == nil,"revoked same-origin redirect retained identity")
  }
  heldPremium.open()
  let cursor = try RepositoryRequests(primary:RepositoryAttempt(premiumFile,access:.premium("premium-test",PremiumAuthority.normal(premiumFile)!),
     headers:["ryukSignUUID":"premium-test"],cacheable:false))
  Wire.replies[premiumFile] = [.init(status:302,headers:["Location":"https://premium.example/next"])]
  let probed = try await DownloadTransport.prepare(cursor,probe:true)
  check(probed.request.value(forHTTPHeaderField:"ryukSignUUID") == "premium-test" && probed.premiumAttempt == cursor.primary.premiumAttempt,"safe premium probe lost attempt")
  _ = Wire.takeRequests()
  do {
   _ = try await DownloadTransport.prepare(cursor,probe:true) { _ in try Storage.shared.revokeFixture(premiumFile) }
   check(false,"revoked probe dispatched")
  } catch let failure as RepositoryRequests.Failure {
   check((failure.cause as? URLError)?.code == .userCancelledAuthentication && Wire.takeRequests().isEmpty,"probe sent after revocation")
  }
  try Storage.shared.grantFixture([premiumFile])
  for code in [URLError.Code.networkConnectionLost,.notConnectedToInternet,.timedOut,.dnsLookupFailed] {
   let transfer = Download()
   check(redirect.pauseForNetworkError(URLError(code),download:transfer) && transfer.isPaused && !transfer.isActive,"transient preflight can pause")
  }
  for key in ["RyukSign.github","RyukSign.gitlab","Feather.github","Feather.gitlab","Feather.GitHubToken","RyukSign.gitlabToken"] {
   check(!BackupPolicy.isBackupableSettingKey(key),"auth setting not backed up")
  }
  check(BackupPolicy.isBackupableSettingKey("RyukSign.githubRepositories"),"repository list remains backupable")
  for text in [lab.absoluteString,"https://api.github.com/repos/a/b", "https://premium.example/file.ipa"] {
   let transport = try await DownloadTransport.resolve(url(text))
   check(transport.session(inBackground:true, foreground:foreground, background:background) === foreground && transport.freshOnResume, "no credentialed background or resume replay")
   if text.contains("premium.example") { check(transport.request.value(forHTTPHeaderField:"ryukSignUUID") == "premium-test", "premium header preserved") }
  }
  for text in ["https://github.com/a/b/releases/download/v1/App.ipa","https://gitlab.com/team/app/-/releases/v1/downloads/App.ipa"] {
   Wire.assetLocation = "https://cdn.example/file?signature=test"
   let transport = try await DownloadTransport.resolve(url(text))
   check(transport.request.url!.absoluteString == Wire.assetLocation && transport.freshOnResume, "release preflight resolves a fresh signed URL")
   check(transport.request.value(forHTTPHeaderField:"Authorization") == nil && transport.request.value(forHTTPHeaderField:"PRIVATE-TOKEN") == nil, "signed release needs no provider credentials")
   Wire.assetLocation = "http://cdn.example/file"
   do { _ = try await DownloadTransport.resolve(url(text)); check(false, "release preflight refused downgrade") } catch RepositoryError.invalidURL {}
  }
  let root = URL(fileURLWithPath:CommandLine.arguments[1],isDirectory:true)
  let raw = url("https://raw.githubusercontent.com/owner/app/main/catalog.json")
  let contents = url("https://api.github.com/repos/owner/app/contents/catalog.json?ref=main")
  let gitLabAPI = url("https://gitlab.com/api/v4/projects/team%2Fsub%2Fapp/repository/files/apps%2Fcatalog.json/raw?ref=main")
  let directGH = url("https://api.github.com/repos/owner/app/contents/catalog.json")
  let otherLab = url("https://gitlab.com/team/project/catalog")
  let cookie = HTTPCookie(properties:[.domain:"api.github.com",.path:"/",.name:"RyukTest-"+UUID().uuidString,.value:"cookie-marker",.secure:"TRUE"])!
  HTTPCookieStorage.shared.setCookie(cookie)
  defer { HTTPCookieStorage.shared.deleteCookie(cookie) }
  try gh.setToken(nil)
  Wire.publicSources = [directGH]; _ = Wire.takeRequests()
  var witnessed = Set<AltSource>()
  SourcesViewModel.shared.beginCheck = { ({ _ in }, {}, { outcomes in
   witnessed = Set(outcomes.compactMap { row, result in if case .verifiedPublic = result { return row }; return nil }); return true
  }) }
  let pub = AltSource(directGH); Storage.shared.rows=[pub]; await SourcesViewModel.shared.fetchSources([pub],refresh:true)
  let publicRequests = Wire.takeRequests()
  check(SourcesViewModel.shared.sources[pub]?.name == "Public catalog" && SourceCache.reads == 1 && SourceCache.writes == 1 &&
        publicRequests.first?.value(forHTTPHeaderField:"Accept") == "application/vnd.github.raw+json" &&
        publicRequests.first?.value(forHTTPHeaderField:"Cookie") == nil,"tokenless raw Contents uses a public cache without cookies")
  let priorPublic = SourcesViewModel.shared.sources[pub]!.apps[0].uuid
  try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void,Error>) in
   var observer: AnyCancellable?
   observer = SourcesViewModel.shared.$sources.compactMap { $0[pub]?.apps.first?.uuid }.first(where: { $0 != priorPublic }).sink { _ in
    done.resume(); observer?.cancel()
   }
   do { try gh.setToken("gh-test") } catch { observer?.cancel(); done.resume(throwing:error) }
  }
  check(SourcesViewModel.shared.sources[pub]?.name == "Public catalog" && SourceCache.reads == 1 && SourceCache.writes == 1,
        "authenticated direct Contents decodes raw catalog without using public disk")
  func checkChain(_ requests: [URLRequest], _ api: URL, _ publicURL: URL, _ header: String, _ credential: String) {
   check(requests.compactMap(\.url) == [api,publicURL], "API request precedes public fallback for \(api.path): \(requests.compactMap { $0.url?.path })")
   check(requests[0].value(forHTTPHeaderField:header) == credential, "first request scoped to provider")
   check(["Authorization","PRIVATE-TOKEN","Cookie","ryukSignUUID"].allSatisfy { requests[1].value(forHTTPHeaderField:$0) == nil }, "public fallback has no credentials")
  }
  for status in [401,403,404] {
   for direct in [directGH, gitLabAPI, otherLab] {
    Wire.deniedWhenAuthorized = [direct:status]; Wire.denied = [:]; Wire.publicSources = [direct]; _ = Wire.takeRequests()
    let catalog = await FR.fetchRepositories(from:[direct])
    check(catalog.first?.data.name == "Public catalog","bulk import uses anonymous direct API fallback")
    let isGH = direct == directGH
    let sent = Wire.takeRequests()
    checkChain(sent,direct,direct,isGH ? "Authorization" : "PRIVATE-TOKEN",isGH ? "Bearer gh-test" : "gl-test")
    if isGH {
     check(sent.allSatisfy { $0.value(forHTTPHeaderField:"Accept") == "application/vnd.github.raw+json" },"both direct Contents requests negotiate raw catalog bytes")
    }
   }
   Wire.deniedWhenAuthorized = [:]
   for (input,api,publicURL,header,credential) in [
    (raw,contents,raw,"Authorization","Bearer gh-test"),
    (url("https://github.com/owner/app/blob/main/catalog.json"),contents,raw,"Authorization","Bearer gh-test"),
    (lab,gitLabAPI,lab,"PRIVATE-TOKEN","gl-test")] {
    Wire.denied = [api:status]; Wire.publicSources = [publicURL]; _ = Wire.takeRequests()
    let row = AltSource(input)
    await SourcesViewModel.shared.fetchSources([row],refresh:true)
    check(witnessed == [row] && SourcesViewModel.shared.anonymousCatalog(for:SourcesViewModel.shared.sources[row]!.apps[0])?.0 == row, "anonymous success is public even when configured primary used a provider token")
    check(SourcesViewModel.shared.sources[row]?.name == "Public catalog", "public catalog survives scoped token denial \(status)")
    checkChain(Wire.takeRequests(),api,publicURL,header,credential)
   }
  }
  @MainActor func add(_ input: String, local:Bool = true) async throws -> String {
   try await withCheckedThrowingContinuation { continuation in
    FR.handleSource(input, showAlerts:false,allowGitHubRepository:local) { continuation.resume(with:$0) }
   }
  }
  for text in ["https://u:p@github.com/team/app","https://gitlab.com/team/project?Private_Token=hidden","https://test.example/a?access_token=x","https://test.example/a?TOKEN=x",
               "https://test.example/a#access_token=x","https://test.example/a#/oauth?param=a&%54oKeN=x","https://test.example/a#next=a;%70rivate_token=x"] {
   _ = Wire.takeRequests()
   do { _ = try await add(text); check(false,"embedded credentials refused") }
   catch RepositoryError.embeddedCredentials { check(Wire.takeRequests().isEmpty && Storage.shared.saved.isEmpty,"rejection precedes fetch and save") }
  }
  do { _ = try await add("example.com/apps"); check(false,"bare domain path is not a GitHub repo") } catch RepositoryError.invalidURL {}
  let branchRaw = url("https://raw.githubusercontent.com/owner/app/refs/heads/feature/x/catalog.json")
  let branchAPI = url("https://api.github.com/repos/owner/app/contents/x/catalog.json?ref=feature")
  Wire.denied = [branchAPI:404]; Wire.privateRaw = branchRaw; _ = Wire.takeRequests()
  let imported = await FR.fetchRepositories(from:[branchRaw])
  let branchRequests = Wire.takeRequests()
  check(imported.first?.data.name == "private branch" && branchRequests.compactMap(\.url) == [branchAPI,branchRaw,branchRaw] &&
        branchRequests.map { $0.value(forHTTPHeaderField:"Authorization") } == ["Bearer gh-test",nil,"Bearer gh-test"],"slash-branch private catalog fallback order")
  Storage.shared.rows=[]
  let bulkGate=Wire.Gate(); Wire.gates=[branchAPI:bulkGate]
  let oldCatalogs=Task { await FR.fetchRepositories(from:[branchRaw]) }
  for await _ in bulkGate.entered {break}
  try gh.setToken(nil); try gh.setToken("gh-test")
  bulkGate.open()
  check(await oldCatalogs.value.isEmpty,"ABA token change prevents stale bulk import/save")
  Wire.publicSources = [raw]; Wire.denied = [contents:403]
  check(try await add(raw.absoluteString) == "Public catalog","save returns catalog name")
  let saved = Storage.shared.saved["public.id"]
  check(saved?.0 == raw && saved?.1.iconURL?.absoluteString == "https://icons.example/catalog.png","save preserves catalog identity and icon")
  do { _ = try await add("https://github.com/owner/app/raw/main/catalog.json"); check(false,"duplicate catalog ID rejected") }
  catch RepositoryError.alreadyAdded {}
  _ = Wire.takeRequests()
  do { _ = try await add("https://github.com/owner/app",local:false); check(false,"remote repository added") }
  catch RepositoryError.invalidURL { check(Wire.takeRequests().isEmpty,"remote refuses before fetch") }
  check(try await add("Owner/App") == "app","repository slug accepted as source")
  let catalogURL = url("https://github.com/owner/app")
  check(Storage.shared.saved["github.com/owner/app"]?.0 == catalogURL && GitHubSources.shared.repositories.isEmpty,"regular GitHub source is not browser entry")
  let catalogRow = AltSource(catalogURL)
  let currentHash = String(repeating:"0",count:64), historicalHash = String(repeating:"1",count:64)
  func catalogRelease(_ version:Int, digest:String) -> Wire.Reply {
   .init(status:200,body:#"[{"tag_name":"v\#(version)","draft":false,"prerelease":false,"assets":[{"name":"App.ipa","size":500,"updated_at":"2026-07-25T12:00:00Z","url":"https://api.github.com/repos/owner/app/releases/assets/\#(version)","browser_download_url":"https://github.com/owner/app/releases/download/v\#(version)/App.ipa","digest":"\#(digest)"}]}]"#)
  }
  Wire.replies = [url("https://api.github.com/repos/owner/app/releases?per_page=100&page=1"):[catalogRelease(2,digest:"sha256:" + currentHash)],
                  url("https://api.github.com/repos/owner/app/releases?per_page=100&page=2"):[catalogRelease(1,digest:"SHA256:" + historicalHash)]]
  await SourcesViewModel.shared.fetchSources([catalogRow],refresh:true)
  let catalogApp = SourcesViewModel.shared.sources[catalogRow]!.apps[0]
  check(SourcesViewModel.shared.requiresFreshDownload(for:catalogApp,downloadURL:catalogApp.currentDownloadUrl!) == true &&
        SourcesViewModel.shared.anonymousCatalog(for:catalogApp) == nil && SourceCache.reads == 1 && SourceCache.writes == 1,"token catalog is private and not cached")
  check(catalogApp.sha256 == currentHash && catalogApp.currentAppVersion?.sha256 == currentHash,"current GitHub digest in both catalog representations")
  let older = try await SourcesViewModel.shared.olderVersions(for:catalogApp,page:2)
  check(older.versions.first?.sha256 == historicalHash,"historical release advertises its own digest")
  let badIPA = root.appendingPathComponent("wrong.ipa"), downloads = DelegateBoundary()
  try Data("wrong".utf8).write(to:badIPA)
  for (version,expected) in [(nil,currentHash),(older.versions.first,historicalHash)] as [(ASRepository.App.Version?,String)] {
   let selected = downloads.startDownload(for:catalogApp,version:version)
   do { try ImportVerification.verifyBytes(badIPA,expected:selected?.expectation?.sha256);check(false,"accepted mismatched GitHub release asset") }
   catch let issue as VerificationNotice {check(issue.rejected && issue.expected == expected,"rejected against the wrong version digest")}
  }
  do { _ = try await add("https://github.com/owner/app"); check(false,"duplicate repository URL rejected") }
  catch RepositoryError.alreadyAdded {}
  try GitHubSources.shared.add(GitHubRepository("Owner/App"))
  check(GitHubSources.shared.repositories.map(\.id) == ["owner/app"],"browser still saves separately")
  Wire.denied = [contents:500]; _ = Wire.takeRequests()
  do { _ = try await add(raw.absoluteString); check(false,"server failure is not a public fallback trigger") }
  catch let failure as RepositoryRequests.Failure { check((failure.cause as? NBHTTPFailure)?.status == 500,"server failure status preserved") }
  check(Wire.takeRequests().compactMap(\.url) == [contents],"server error does not attempt anonymous access")
  Storage.shared.rows=[]
  let premiumURL = url("https://premium.example/catalog#installation")
  let dirtyPremium = [url("https://secret.example/catalog?private_token=example"),
                      url("https://fragment.example/catalog#login?next=x;%61ccess_TokEN=example")]
  Wire.publicSources = [premiumURL]; _ = Wire.takeRequests()
  check(try await PremiumManager.shared.activate([premiumURL] + dirtyPremium) == 1 &&
        PremiumAuthority.contains(premiumURL) && PremiumAuthority.roster == [premiumURL],"only safe premium URLs are registered and persisted")
  check(Wire.takeRequests().map { $0.url?.host } == ["premium.example"],"activation never fetches a rejected premium URL")
  do { _ = try await PremiumManager.shared.activate(dirtyPremium); check(false,"unsafe-only activation rejected") }
  catch PremiumManager.PremiumError.empty {}
  check(PremiumAuthority.contains(premiumURL) && PremiumAuthority.roster == [premiumURL],"rejected activation leaves existing premium URLs intact")
  Wire.publicSources = []
  let lookup = url("https://api.github.com/repos/a/b/releases/tags/v1"), browser = url("https://github.com/a/b/releases/download/v1/App.ipa")
  Wire.assetLocation = "https://cdn.example/public?signature=fresh"
  for status in [401,403,404] {
   Wire.denied = [lookup:status]; _ = Wire.takeRequests()
   let download = try await DownloadTransport.resolve(browser)
   check(download.request.url?.absoluteString == Wire.assetLocation && download.freshOnResume,"public release uses preflight after token denial")
   let sent = Wire.takeRequests()
   check(sent.compactMap(\.url) == [lookup,lookup,browser] && sent.map { $0.value(forHTTPHeaderField:"Authorization") } == ["Bearer gh-test",nil,nil],"lookup and browser fallback stay anonymous")
  }
  Wire.assetLocation = "http://cdn.example/insecure"
  do { _ = try await DownloadTransport.resolve(browser); check(false,"public fallback cannot follow downgrade") }
  catch RepositoryError.invalidURL {}
  Wire.denied = [:]
  Wire.assetLocation = "https://cdn.example/fresh?signature=ok"
  let list = url("https://api.github.com/repos/owner/app/releases?per_page=100")
  let repo = try GitHubRepository("https://github.com/Owner/App.git")
  let assetAPI = url("https://api.github.com/repos/owner/app/releases/assets/9")
  let assetBrowser = url("https://github.com/owner/app/releases/download/v2/App.ipa")
  let labBrowser = url("https://gitlab.com/team/app/-/releases/v1/downloads/App.ipa")
  let labAssetAPI = url("https://gitlab.com/api/v4/projects/team%2Fapp/releases/v1/downloads/App.ipa")
  let cdnURL = url("https://cdn.example/fresh?signature=ok"), sameOrigin = url("https://api.github.com/redirected")
  let timed = DelegateBoundary()
  timed.owner.url = assetAPI; timed.owner.browserDownloadURL = assetBrowser
  Wire.replies = [assetAPI:[.init(status:403)],assetBrowser:[.init(status:0,error:.timedOut),.init(status:200),.init(status:200,body:"PKresumed public asset")]]
  _ = Wire.takeRequests()
  timed.startTransfer(timed.owner)
  await timed.owner.preparation?.value
  check(timed.owner.isPaused && !timed.owner.isActive,"anonymous probe timeout pauses the transfer")
  let resumedPublic:Data? = await withCheckedContinuation { done in timed.terminal={done.resume(returning:$0)}; timed.resumeDownload(timed.owner) }
  let timeoutWire = Wire.takeRequests()
  check(timeoutWire.compactMap(\.url) == [assetAPI,assetBrowser,assetBrowser,assetBrowser] &&
        timeoutWire.dropFirst().allSatisfy { !DownloadTransport.hasCredentials($0) } &&
        resumedPublic == Data("PKresumed public asset".utf8),"resuming a timed-out anonymous probe never retries the denied credential")
  timed._foregroundSession.invalidateAndCancel()
  let lookupAsset = url("https://api.github.com/repos/a/b/releases/assets/7")
  let tagTransfer = DelegateBoundary()
  tagTransfer.owner.url = browser
  let metadata = #"{"id":4,"tag_name":"v1","draft":false,"prerelease":false,"assets":[{"id":7,"name":"App.ipa"}]}"#
  Wire.replies = [lookup:[.init(status:403),.init(status:0,error:.timedOut),.init(status:200,body:metadata)],
                  lookupAsset:[.init(status:200),.init(status:200,body:"PKtag asset")]]
  _ = Wire.takeRequests()
  tagTransfer.startTransfer(tagTransfer.owner); await tagTransfer.owner.preparation?.value
  check(tagTransfer.owner.isPaused,"anonymous tag lookup timeout pauses")
  let tagBytes:Data? = await withCheckedContinuation { done in tagTransfer.terminal={done.resume(returning:$0)}; tagTransfer.resumeDownload(tagTransfer.owner) }
  let tagWire = Wire.takeRequests()
  check(tagWire.compactMap(\.url) == [lookup,lookup,lookup,lookupAsset,lookupAsset] && tagWire.first?.value(forHTTPHeaderField:"Authorization") == "Bearer gh-test" &&
        tagWire.dropFirst().allSatisfy { !DownloadTransport.hasCredentials($0) } && tagBytes == Data("PKtag asset".utf8),"tag lookup resumes anonymously without replaying the denied credential")
  tagTransfer._foregroundSession.invalidateAndCancel()
  let branchTransfer = DelegateBoundary()
  branchTransfer.owner.url = branchRaw
  Wire.replies = [branchAPI:[.init(status:404)],branchRaw:[.init(status:0,error:.timedOut),.init(status:404),.init(status:302,headers:["Location":cdnURL.absoluteString])],
                  cdnURL:[.init(status:200,body:"PKbranch asset")]]
  _ = Wire.takeRequests()
  branchTransfer.startTransfer(branchTransfer.owner); await branchTransfer.owner.preparation?.value
  check(branchTransfer.owner.isPaused,"anonymous slash-branch probe timeout pauses")
  let branchBytes:Data? = await withCheckedContinuation { done in branchTransfer.terminal={done.resume(returning:$0)}; branchTransfer.resumeDownload(branchTransfer.owner) }
  let resumedBranchWire = Wire.takeRequests()
  check(resumedBranchWire.compactMap(\.url) == [branchAPI,branchRaw,branchRaw,branchRaw,cdnURL] &&
        resumedBranchWire.map { $0.value(forHTTPHeaderField:"Authorization") } == ["Bearer gh-test",nil,nil,"Bearer gh-test",nil] &&
        branchBytes == Data("PKbranch asset".utf8),"slash-branch resume retains the authenticated raw tail")
  branchTransfer._foregroundSession.invalidateAndCancel()
  for (status,target,finalStatus) in [(401,assetAPI,200),(403,sameOrigin,200),(404,cdnURL,200),(403,assetAPI,404)] {
   let m = DelegateBoundary(); let d = m.owner; d.url = assetAPI; d.browserDownloadURL = assetBrowser
   let success = Wire.Reply(status:200,body:"PKexact asset bytes")
   Wire.replies = target == assetAPI ? [assetAPI:[success,.init(status:status)]] :
    [assetAPI:[.init(status:302,headers:["Location":target.absoluteString])],target:[.init(status:status)]]
   Wire.replies[assetBrowser] = [success,.init(status:finalStatus,body:finalStatus == 200 ? "PKexact asset bytes" : "private error")]
   let sample = try PropertyListSerialization.data(fromPropertyList:["bytes":17],format:.binary,options:0)
   try m.resumeStore.save(sample,id:d.resumeID,freshOnResume:false)
   _ = Wire.takeRequests()
   let imported: Data? = await withCheckedContinuation { done in
    m.terminal = { done.resume(returning:$0) }; m.startTransfer(d)
   }
   let sent = Wire.takeRequests()
   check(sent.compactMap(\.url) == [assetAPI,target,assetBrowser,assetBrowser],"transfer denial consumes exactly one anonymous candidate")
   check(sent.suffix(2).allSatisfy { !DownloadTransport.hasCredentials($0) } && (target != cdnURL || !DownloadTransport.hasCredentials(sent[1])),"transfer fallback uses no credentials")
   check(imported == (finalStatus == 200 ? Data("PKexact asset bytes".utf8) : nil) && d.freshOnResume && m.resumeStore.load(d.resumeID) == nil,"only successful bytes imported; previous resume data deleted")
   m._foregroundSession.invalidateAndCancel()
  }
  let noAsset = DelegateBoundary()
  noAsset.owner.url = browser
  noAsset.owner.acquisition = PublicAcquisition()
  let cleanFallback = url("https://cdn.example/clean")
  Wire.replies = [lookup:[.init(status:200,body:#"{"id":4,"tag_name":"v1","draft":false,"prerelease":false,"assets":[]}"#)],
                  browser:[.init(status:302,headers:["Location":cleanFallback.absoluteString])],
                  cleanFallback:[.init(status:200,body:"PKpublic release")]]
  _ = Wire.takeRequests()
  let publicBytes: Data? = await withCheckedContinuation { done in noAsset.terminal={done.resume(returning:$0)}; noAsset.startTransfer(noAsset.owner) }
  let publicWire = Wire.takeRequests()
  check(publicBytes == Data("PKpublic release".utf8) && publicWire.compactMap(\.url) == [lookup,browser,cleanFallback] &&
        publicWire.dropFirst().allSatisfy { !DownloadTransport.hasCredentials($0) },"missing metadata asset downloads from anonymous browser URL")
  check(DownloadTransport.hasCredentials(publicWire[0]) && noAsset.owner.completedAssetPath == nil,"credentialed missing metadata withholds fallback witness")
  noAsset._foregroundSession.invalidateAndCancel()
  let listed = url("https://asset.example/app"), landing = url("https://public.example/final"), hidden = url("https://denied.example/file")
  for variant in ["clean","denied-hop","credential-hop","signed-query","challenge","denied-final","denied-probe"] {
   let m = DelegateBoundary(), gate = Wire.Gate()
   let probe = variant == "denied-probe"
   m.owner.url = probe ? browser : listed
   m.owner.acquisition = PublicAcquisition()
   let transferURL = probe ? hidden : listed
   Wire.gates[transferURL] = gate
   Wire.replies = [transferURL:[.init(status:200,body:"PKdownload",responseURL:variant == "denied-final" ? hidden : landing)]]
   if probe {
    Wire.replies[lookup] = [.init(status:404),.init(status:404)]
    Wire.replies[browser] = [.init(status:302,headers:["Location":hidden.absoluteString])]
   }
   m.startTransfer(m.owner); for await _ in gate.entered { break }
   let task = m.owner.task!
   if ["denied-hop","credential-hop","signed-query"].contains(variant) {
    var proposed = URLRequest(url:variant == "denied-hop" ? hidden : variant == "signed-query" ? url("https://asset.example/app?signature=opaque") : listed)
    if variant == "credential-hop" { proposed.setValue("Bearer fixture",forHTTPHeaderField:"Authorization") }
    m.urlSession(m._foregroundSession,task:task,willPerformHTTPRedirection:HTTPURLResponse(url:listed,statusCode:302,httpVersion:nil,headerFields:nil)!,newRequest:proposed) { _ in }
   } else if variant == "challenge" {
    let space = URLProtectionSpace(host:"asset.example",port:443,protocol:"https",realm:nil,authenticationMethod:NSURLAuthenticationMethodHTTPBasic)
    let challenge = URLAuthenticationChallenge(protectionSpace:space,proposedCredential:nil,previousFailureCount:0,failureResponse:nil,error:nil,sender:AssetChallengeSender())
    m.urlSession(m._foregroundSession,task:task,didReceive:challenge) { _,_ in }
   }
   let bytes:Data? = await withCheckedContinuation { done in m.terminal = {done.resume(returning:$0)}; gate.open() }
   check(bytes == Data("PKdownload".utf8),"asset tracing preserves normal import")
   if variant == "clean" {
    check(m.owner.completedAssetPath?.first == listed && m.owner.completedAssetPath?.last == landing,"asset trace binds actual final HTTP response")
   } else { check(m.owner.completedAssetPath == nil,"withhold \(variant) asset witness") }
   m._foregroundSession.invalidateAndCancel()
   _ = Wire.takeRequests()
  }
  let insecure = DelegateBoundary()
  insecure.owner.url=assetAPI; insecure.owner.browserDownloadURL=assetBrowser
  Wire.replies = [assetAPI:[.init(status:200),.init(status:403)],assetBrowser:[.init(status:302,headers:["Location":"http://cdn.example/blocked"])]]
  let refused: Data? = await withCheckedContinuation { done in insecure.terminal={done.resume(returning:$0)}; insecure.startTransfer(insecure.owner) }
  check(refused == nil && insecure.owner.isCancelled && Wire.takeRequests().compactMap(\.url) == [assetAPI,assetAPI,assetBrowser],"transfer fallback refuses downgrade without importing or sending cleartext")
  insecure._foregroundSession.invalidateAndCancel()
  for pause in [true,false] {
   let m = DelegateBoundary(); let d = m.owner; d.url=assetAPI; d.browserDownloadURL=assetBrowser
   let gate=Wire.Gate()
   Wire.gates=[assetBrowser:gate]
   Wire.replies=[assetAPI:[.init(status:200),.init(status:403)],assetBrowser:[.init(status:200)]]
   d.bytesDownloaded=10; d.totalBytes=100; d.progress=0.1
   _ = Wire.takeRequests()
   m.startTransfer(d); for await _ in gate.entered {break}
   check(d.bytesDownloaded == 0 && d.totalBytes == 0 && d.progress == 0,"anonymous fallback starts at zero")
   let preparation=d.preparation
   if pause { m.pauseDownload(d) } else {m.cancelDownload(d)}
   gate.open(); await preparation?.value
   let stale=m._foregroundSession.downloadTask(with:assetAPI)
   m.urlSession(m._foregroundSession,downloadTask:stale,didFinishDownloadingTo:root)
   check(Wire.takeRequests().compactMap(\.url) == [assetAPI,assetAPI,assetBrowser] && d.task == nil && (pause ? d.isPaused : d.isCancelled),"stopped replacement cannot import or start its transfer")
   m._foregroundSession.invalidateAndCancel()
  }
  for status in [401,403,404] {
   Wire.deniedWhenAuthorized = [list:status,assetAPI:status,labAssetAPI:status]; _ = Wire.takeRequests()
   let releases = try await GitHubClient.releases(repo).items
   checkChain(Wire.takeRequests(),list,list,"Authorization","Bearer gh-test")
   let item = GitHubDownload(repository:repo,release:releases[0],asset:releases[0].assets[0])
   let result = try await DownloadTransport.resolve(item.url,browserURL:item.asset.browser_download_url)
   check(result.request.url?.absoluteString == Wire.assetLocation,"public GitHub asset preflight")
   checkChain(Wire.takeRequests(),assetAPI,assetBrowser,"Authorization","Bearer gh-test")
   let labResult = try await DownloadTransport.resolve(labBrowser)
   check(labResult.request.url?.absoluteString == Wire.assetLocation,"public GitLab release preflight")
   checkChain(Wire.takeRequests(),labAssetAPI,labBrowser,"PRIVATE-TOKEN","gl-test")
  }
  Wire.deniedWhenAuthorized = [:]
  let inventory = GitHubSources.shared, checker = AppUpdateChecker.shared
  let row = Imported("tracked","bundle","1")
  Storage.shared.context.imported = [row]
  AppOrigins.shared.set(.init(source:repo.source,appID:repo.source+"/release/App.ipa",name:"App.ipa",version:"v1"),for:"tracked")
  @MainActor func seedUpdate() async {
   await inventory.load(repo)
   if checker.gitHubUpdate(for:row) == nil {
    for await _ in checker.$updates.values where checker.gitHubUpdate(for:row) != nil {break}
   }
   check(checker.updateCount == 1,"library shows seeded release update")
  }
  for (first,second,revoked) in [(Wire.Reply(status:401),Wire.Reply(status:404),true),
     (.init(status:404),.init(status:404),true),(.init(status:403),.init(status:0,error:.timedOut),true),
     (.init(status:403,headers:["X-RateLimit-Remaining":"0"]),nil,false),
     (.init(status:403,headers:["Retry-After":"9"]),nil,false),
     (.init(status:429),nil,false),(.init(status:503),nil,false),(.init(status:0,error:.notConnectedToInternet),nil,false),
     (.init(status:0,error:.timedOut),nil,false)] as [(Wire.Reply,Wire.Reply?,Bool)] {
   await seedUpdate()
   let old = checker.gitHubUpdate(for:row)!
   Wire.replies = [list:[first]+[second].compactMap{$0}]
   await inventory.load(repo)
   check((inventory.releases[repo] == nil) == revoked && (checker.gitHubUpdate(for:row) == nil) == revoked &&
         checker.updateCount == (revoked ? 0 : 1) && inventory.contains(old) != revoked,"inventory denial provenance governs updates and actions")
  }
  await seedUpdate()
  let privateUpdate=checker.gitHubUpdate(for:row)!
  Wire.deniedWhenAuthorized=[list:403]
  await inventory.load(repo)
  check(inventory.releases[repo]?.first?.id == 5 && !inventory.contains(privateUpdate) && checker.gitHubUpdate(for:row) == nil,"public success replaces private snapshot")
  let action=DelegateBoundary()
  action.startGitHubDownload(privateUpdate)
  check(action.started.isEmpty,"retained update action cannot use a replaced private inventory")
  Wire.replies=[list:[.init(status:401),.init(status:0,error:.timedOut)]]
  await inventory.load(repo)
  check(inventory.releases[repo]?.first?.id == 5,"authenticated denial does not revoke the anonymous snapshot")
  Wire.deniedWhenAuthorized=[:]
  await seedUpdate()
  let computeGate=Wire.Gate()
  ComputeClock.lock.withLock {ComputeClock.armed=computeGate}
  NotificationCenter.default.post(name:.skippedUpdatesChanged,object:nil)
  for await _ in computeGate.entered {break}
  let oldComputation=checker.inFlight
  let staleGate=Wire.Gate(); Wire.gates=[list:staleGate]
  let staleLoad=Task { await inventory.load(repo) }
  for await _ in staleGate.entered {break}
  inventory.remove(repo); try gh.setToken(nil); try inventory.add(repo); try gh.setToken("gh-test")
  Wire.replies=[list:[.init(status:200,body:"[]"),.init(status:200,body:"[]")]]
  await inventory.load(repo)
  staleGate.open(); await staleLoad.value
  computeGate.open(); await oldComputation?.value
  check(inventory.releases[repo]?.isEmpty == true && !inventory.contains(privateUpdate) && checker.updateCount == 0 &&
        checker.gitHubUpdate(for:row) == nil,"prior-generation inventory and computed update cannot publish after re-add")
  Wire.replies=[:]
  await GitHubSources.shared.load(repo); _ = Wire.takeRequests()
  await GitHubSources.shared.refreshStale()
  check(Wire.takeRequests().isEmpty,"fresh repository not refetched")
  Wire.denied = [list:429]; await GitHubSources.shared.load(repo)
  check(GitHubSources.shared.releases[repo]?.first?.id == 5 && GitHubSources.shared.errors[repo] != nil,"rate limits preserve last release inventory")
  Wire.denied = [:]
  let publicTag = url("https://github.com/a/b/releases/download/feature%2Fx/App.ipa")
  try gh.setToken(nil)
  check(try await DownloadTransport.resolve(publicTag).request.url?.absoluteString == Wire.assetLocation,"encoded slash in public release tag")
  try gl.setToken(nil)
  _ = Wire.takeRequests()
  let blocked = url("http://cdn.example/blocked")
  for (start,hop) in [(assetBrowser,listed),(labBrowser,listed),(assetBrowser,hidden),(labBrowser,blocked)] {
   let m = DelegateBoundary(), gate = Wire.Gate()
   m.owner.url = start
   m.owner.acquisition = PublicAcquisition()
   Wire.gates[start] = gate
   Wire.replies = [start:[.init(status:302,redirect:hop)],hop:[.init(status:302,redirect:landing)],landing:[.init(status:200,body:"PKrelease")]]
   m.startTransfer(m.owner)
   for await _ in gate.entered {break}
   check(m.owner.task?.originalRequest?.url == start && m.owner.freshOnResume && m.owner.resumeClosed,
         "first anonymous release request belongs to the download, not a probe")
   let data:Data? = await withCheckedContinuation { done in m.terminal={done.resume(returning:$0)}; gate.open() }
   let sent = Wire.takeRequests()
   check(sent.allSatisfy { !DownloadTransport.hasCredentials($0) } && sent.compactMap(\.url) == (hop == blocked ? [start] : [start,hop,landing]),
         "follow anonymous release redirects without cleartext or extra requests")
   if hop == blocked {
    check(data == nil && m.owner.isCancelled,"refuse release downgrade")
   } else {
    check(data == Data("PKrelease".utf8),"download anonymous release")
    let path = m.owner.completedAssetPath
    if hop == hidden { check(path == nil,"denied release hop invalidates provenance") }
    else { check(path?.first == start && path?.contains(hop) == true && path?.last == landing,"trace actual release chain") }
   }
   m._foregroundSession.invalidateAndCancel()
  }
  Wire.replies = [:]
  try gl.setToken("gl-test")
  try gh.setToken("gh-test")
  let docs = root.appendingPathComponent("Documents"), store = DownloadResumeStore(caches:root.appendingPathComponent("Caches"), documents:docs)
  let id = UUID(), fm = FileManager.default
  try fm.createDirectory(at:docs,withIntermediateDirectories:true)
  let legacy = docs.appendingPathComponent("ResumeData_legacy.data"), keep = docs.appendingPathComponent("keep.data")
  try Data().write(to: legacy); try Data().write(to: keep)
  func plist(_ value: [String: Any]) throws -> Data { try PropertyListSerialization.data(fromPropertyList:value,format:.binary,options:0) }
  let bytes = try plist(["bytesReceived":17,"headers":["Authorization":"secret","pRiVaTe-ToKeN":"secret","X-Api-Key":"secret","Accept":"*/*"]])
  try store.save(bytes,id:id,freshOnResume:false)
  let restored = try PropertyListSerialization.propertyList(from:store.load(id)!,format:nil) as! [String: Any]
  check(restored["bytesReceived"] as? Int == 17 && restored["headers"] as? [String:String] == ["Accept":"*/*"],"scrub headers without losing public progress")
  for path in [store.directory, store.directory.appendingPathComponent(id.uuidString)] {
   check(try path.resourceValues(forKeys:[.isExcludedFromBackupKey]).isExcludedFromBackup == true,"resume state excluded from backup")
  }
  check(try fm.attributesOfItem(atPath: store.directory.appendingPathComponent(id.uuidString).path)[.protectionKey] as? String ==
        FileProtectionType.completeUntilFirstUserAuthentication.rawValue, "resume file has actual first-unlock protection")
  try store.save(bytes,id:id,freshOnResume:true)
  check(store.load(id) == nil,"credentialed progress never persisted")
  let archive = try NSKeyedArchiver.archivedData(withRootObject: auth as NSURLRequest, requiringSecureCoding:true)
  try store.save(plist(["NSURLSessionResumeOriginalRequest":archive]),id:id,freshOnResume:false)
  check(store.load(id) == nil,"opaque authenticated archive rejected")
  try store.save(plist(["serializedHeaders":"Accept: */*\r\npRiVaTe-ToKeN: secret"]),id:id,freshOnResume:false)
  check(store.load(id) == nil,"serialized header lines never persisted")
  try store.save(plist(["NSURLSessionDownloadURL":"https://cdn.example/path?signature=test"]),id:id,freshOnResume:false)
  check(store.load(id) == nil,"unexpected signed URL rejected")
  try store.save(bytes,id:id,freshOnResume:false); try store.remove(id)
  check(store.load(id) == nil,"terminal cleanup removes progress")
  let owner = Download(), manager = ResumeManager(resumeStore:store)
  let task = foreground.downloadTask(with:url("https://public.example/asset.ipa"))
  owner.task = task
  manager.saveResumeData(bytes,for:owner,task:task)
  check(store.load(owner.resumeID) != nil,"public transfer pause stores progress")
  manager.closeResumeData(for:owner)
  manager.saveResumeData(bytes,for:owner,task:task)
  check(store.load(owner.resumeID) == nil,"late callback cannot recreate terminal progress")
  try store.save(bytes,id:id,freshOnResume:false); try store.clean()
  check(store.load(id) == nil && !fm.fileExists(atPath:legacy.path) && fm.fileExists(atPath:keep.path),"launch cleanup preserves other Documents")
  let origin = AppOrigin(source:"https://github.com/owner/app",appID:"https://github.com/owner/app/release/App-v1.ipa",name:"App-v1.ipa",version:"v1")
  let release = GitHubRelease(id:2,tag_name:"v2",name:nil,body:nil,draft:false,prerelease:false,assets:[.init(id:1,name:"Other.ipa"),.init(id:2,name:"App-v2.ipa")])
  let pick = GitHubDownload.update(for:origin,in:repo,releases:[release],newer:VersionCheck.isNewerVersion)
  check(pick?.asset.id == 2 && pick?.url.absoluteString == "https://api.github.com/repos/owner/app/releases/assets/2","repository and asset variant match")
  check(GitHubDownload.update(for:origin,in:try GitHubRepository("other/app"),releases:[release],newer:{ $0 > $1 }) == nil,"unrelated repository rejected")
  let armOrigin = AppOrigin(source:repo.source,appID:repo.source + "/release/armv7-v7.ipa",name:"armv7-v7.ipa",version:"v7")
  let armRelease = GitHubRelease(id:8,tag_name:"v8",name:nil,body:nil,draft:false,prerelease:false,assets:[.init(id:3,name:"armv8-v8.ipa")])
  check(GitHubDownload.update(for:armOrigin,in:repo,releases:[armRelease],newer:VersionCheck.isNewerGitHubVersion) == nil,"architecture digits are not version tokens")
  for (old,new) in [("v2.0-beta.1","v2.0-beta.2"),("v2.0-beta.2","v2.0")] {
   let oldOrigin = AppOrigin(source:repo.source,appID:repo.source + "/prerelease/App.ipa",name:"App.ipa",version:old)
   let release = GitHubRelease(id:3,tag_name:new,name:nil,body:nil,draft:false,prerelease:new.contains("-"),assets:[.init(id:4,name:"App.ipa")])
   check(GitHubDownload.update(for:oldOrigin,in:repo,releases:[release],newer:VersionCheck.isNewerGitHubVersion) != nil &&
         !VersionCheck.isNewerGitHubVersion(old,than:new),"prerelease update precedence")
  }
  let source = AltSource(lab)
  Storage.shared.rows = [source]
  await SourcesViewModel.shared.fetchSources([source])
  check(witnessed.isEmpty && SourcesViewModel.shared.anonymousCatalog(for:SourcesViewModel.shared.sources[source]!.apps[0]) == nil, "an ordinary row served with credentials is not public")
  check(SourcesViewModel.shared.sources[source]?.name == "private catalog" && SourceCache.reads == 1 && SourceCache.writes == 1,"private source bypasses cache in both directions")
  let actual: Data? = await withCheckedContinuation { continuation in
   let session = URLSession(configuration:.ephemeral,delegate:PauseDelegate { continuation.resume(returning:$0) },delegateQueue:nil)
   session.downloadTask(with:url(CommandLine.arguments[2])).resume()
   session.finishTasksAndInvalidate()
  }
  guard let actual else { check(false,"CFNetwork must produce real resume data"); return }
  let privateApp = SourcesViewModel.shared.sources[source]!.apps[0]
  let assetURL = url("https://cdn.example/app.ipa")
  try store.save(actual,id:id,freshOnResume:SourcesViewModel.shared.requiresFreshDownload(for:privateApp,downloadURL:assetURL)!)
  check(store.load(id) == nil,"private feed never persists a real path-only transfer")
  let privateCatalog = SourcesViewModel.shared.sources[source]!
  let choice = AppUpdate.Candidate(sourceID:source.identifier!,sourceName:"Private",repository:privateCatalog,app:privateApp)
  let retainedUpdate = AppUpdate(id:"app",name:"Private app",installedVersion:"1",libraryUUID:"copy",libraryUUIDs:["copy"],candidates:[choice],isPinned:true,isOnlyChoice:true)
  let updatesManager = DownloadManager.shared
  check(checker.autoUpdate(retainedUpdate) && updatesManager.altStarts == [assetURL],"live catalog update starts")
  await SourcesViewModel.shared.fetchSources([source],refresh:true)
  check(SourcesViewModel.shared.sources[source]!.apps[0].uuid != privateApp.uuid && checker.isCurrent(choice) &&
        updatesManager.startDownload(for:privateApp) != nil && updatesManager.altPrivate == [true,true],"retained detail still downloads privately across UUID churn")
  Wire.denied = [gitLabAPI:401,lab:404]
  await SourcesViewModel.shared.fetchSources([source],refresh:true)
  check(SourcesViewModel.shared.sources[source] == nil && !checker.autoUpdate(retainedUpdate) &&
        !checker.startUpdate(choice) && updatesManager.altStarts == [assetURL,assetURL],"retained AltStore update actions refuse an evicted private candidate")
  check(updatesManager.startDownload(for:privateApp) == nil && updatesManager.altStarts == [assetURL,assetURL],"evicted private detail cannot start its asset transfer")
  Wire.denied = [:]
  Wire.publicSources = [lab]; Wire.deniedWhenAuthorized = [gitLabAPI:403]
  await SourcesViewModel.shared.fetchSources([source],refresh:true)
  let publicApp = SourcesViewModel.shared.sources[source]!.apps[0]
  let ordinary = url("https://ordinary.example/catalog"), ordinaryRow = AltSource(ordinary)
  Wire.publicSources.insert(ordinary)
  for (reply,denial,label) in [(Wire.Reply(status:403,headers:["X-RateLimit-Remaining":"0"]),false,"rate limit"),
                               (.init(status:403,headers:["Retry-After":"60"]),false,"rate limit"),
                               (.init(status:404),true,"terminal 404"),
                               (.init(status:200,body:"not JSON",responseURL:url("https://denied.example/bad")),true,"malformed redirect")] {
   await SourcesViewModel.shared.fetchSources([ordinaryRow],refresh:true)
   let app = SourcesViewModel.shared.sources[ordinaryRow]!.apps[0]
   Wire.replies[ordinary] = [reply]
   var revoked = false
   let classified = await SourcesViewModel.shared.backgroundCheck([ordinaryRow]) {
    ({ row in revoked = row == ordinaryRow }, {}, { outcomes in
     if case .deniedOrAuthenticated = outcomes[ordinaryRow] { return denial }
     return !denial && outcomes.isEmpty
    })
   }
   check(classified && revoked == denial && (SourcesViewModel.shared.anonymousCatalog(for:app) == nil) == denial,
         "\(label) settlement and foreground evidence")
  }
  await SourcesViewModel.shared.fetchSources([source],refresh:true)
  for status in [401,403] {
   let beforeDenial = SourcesViewModel.shared.sources[source]!.apps[0]
   check(SourcesViewModel.shared.anonymousCatalog(for:beforeDenial) != nil,"foreground evidence before background check")
   let old = Wire.Gate()
   Wire.gates[lab] = old
   let older = Task { await SourcesViewModel.shared.refreshStale([source]) }
   for await _ in old.entered { break }
   Wire.denied = [gitLabAPI:status,lab:status]
   let observed = await SourcesViewModel.shared.backgroundCheck([source]) {
    ({ _ in }, {}, { outcomes in if case .deniedOrAuthenticated = outcomes[source] { return true }; return false })
   }
   check(observed, "terminal access denial must settle")
   check(SourcesViewModel.shared.anonymousCatalog(for:beforeDenial) == nil, "background denial revoked foreground acquisition")
   old.open(); await older.value
   check(SourcesViewModel.shared.anonymousCatalog(for:SourcesViewModel.shared.sources[source]!.apps[0]) == nil, "older fetch resurrected denied evidence")
   Wire.denied = [:]
   await SourcesViewModel.shared.fetchSources([source],refresh:true)
  }
  try store.save(actual,id:id,freshOnResume:SourcesViewModel.shared.requiresFreshDownload(for:publicApp,downloadURL:assetURL)!)
  guard let persisted = store.load(id) else { check(false,"public CFNetwork resume archive persisted"); return }
  let file = store.directory.appendingPathComponent(id.uuidString)
  check(try file.resourceValues(forKeys:[.isExcludedFromBackupKey]).isExcludedFromBackup == true &&
        fm.attributesOfItem(atPath:file.path)[.protectionKey] as? String == FileProtectionType.completeUntilFirstUserAuthentication.rawValue,"real resume file protected")
  let resumed: Data = try await withCheckedThrowingContinuation { continuation in
   foreground.downloadTask(withResumeData:persisted) { location,response,error in
    do {
     if let error { throw error }
     check((response as? HTTPURLResponse)?.statusCode == 206,"resumed request receives partial content")
     continuation.resume(returning:try Data(contentsOf:location!))
    } catch { continuation.resume(throwing:error) }
   }.resume()
  }
  check(resumed == Data(repeating:90,count:524288),"resumed payload includes exact prefix and suffix")
  try gl.setToken(nil)
  check(SourcesViewModel.shared.sources[source] == nil && gh.token == "gh-test" && gl.token == nil,"removal immediately evicts catalog and leaves other provider intact")
  let message: String? = await withCheckedContinuation { continuation in
   NBFetchService().fetch(from:url("https://private-user:private-pass@log.example/missing?signature=private-query")) { (result: Result<ASRepository,Error>) in
    switch result {
    case .failure(let error): continuation.resume(returning:error.localizedDescription)
    case .success: continuation.resume(returning:nil)
    }
   }
  }
  check(message != nil && NetworkLog.shared.messages.contains(where:{ $0.contains("log.example") }), "network failure was diagnosed")
  let diagnostics = NetworkLog.shared.messages.joined() + (message ?? "")
  check(!["private-user","private-pass","private-query"].contains(where:diagnostics.contains), "logs and errors redact URL credentials")
  print("PASS: Keychain, scoped headers, traversal, redirect isolation, release preflight, resume storage, source cache and update matching")
 }
}
'''


def test_github_gitlab_auth(mutate=False, denial_mutation=None, asset_mutation=None):
    with tempfile.TemporaryDirectory(prefix="ryuksign-provider-") as temp:
        work = Path(temp)
        files = [KIT / "AuthRedirectPolicy.swift", KIT / "NBFetchService.swift",
                 *[APP / name for name in ("SourceURLPolicy.swift","PremiumOrigin.swift","RepositoryAuth.swift", "GitHubClient.swift", "DownloadTransport.swift",
                                           "DownloadResumeStore.swift", "GitHubSources.swift")],
                 ROOT / "RyukSign/Views/Sources/SourcesViewModel.swift", ROOT / "RyukSign/Utilities/ImportVerification.swift"]
        manager = (ROOT / "RyukSign/Backend/Observable/DownloadManager.swift").read_text()
        versions = (ROOT / "RyukSign/Backend/Observable/AppUpdateChecker.swift").read_text()
        fr = (ROOT / "RyukSign/Utilities/FR.swift").read_text()
        delegates = (ROOT / "RyukSign/Backend/Observable/DownloadManager+Delegates.swift").read_text()
        if asset_mutation in ("hop", "final"):
            old, new = {
                "hop": ("download.recordAssetHop(from: response.url, request: next, final: false)", ""),
                "final": ("let final = (downloadTask.response as? HTTPURLResponse)?.url", "let final = download.url"),
            }[asset_mutation]
            assert delegates.count(old) == 1
            delegates = delegates.replace(old, new)
        backup = (ROOT / "RyukSign/Backend/Observable/BackupManager.swift").read_text()
        premium = (ROOT / "RyukSign/Backend/Observable/PremiumManager.swift").read_text()
        code = [repository(), github_catalog(include_learning=True).replace("UserDefaults.standard", "fixtureDefaults"),
                production("RyukSign/Backend/Observable/DownloadFailure.swift", ("NimbleJSON",)),
                (ROOT / "tests/premium_commit_point.swift").read_text(), STUBS[:STUBS.index("final class Storage:")], declaration(STUBS,"final class SkippedUpdatesManager"),
                declaration(STUBS,"enum AutoSignManager"),
                "@MainActor extension PremiumManager { enum PremiumError:Error {case empty, noDeviceID}; func refresh() {}; "
                "func activate(_ urls:[URL]) async throws -> Int {try await _activate(with:urls,generation:PremiumAuthority.generation)}\n"
                + declaration(premium,"private func _activate(") + "\n}",
                production("RyukSign/Backend/Storage/AppOrigins.swift").replace("URL.applicationSupportDirectory",'URL(fileURLWithPath:CommandLine.arguments[1])'),
                production("RyukSign/Backend/Observable/AppUpdateChecker.swift",("CoreData","AltSourceKit")).replace("UserDefaults.standard","fixtureDefaults")
                .replace("{ Self._compute(input) }.value","{ let result = Self._compute(input); await ComputeClock.afterComputation(); return result }.value"),
                "extension AppUpdateChecker {var inFlight: Task<Void,Never>? {_task}}",
                "enum FR {\n" + declaration(fr, "@MainActor static func handleSource(") + "\n@MainActor "
                + declaration(fr, "static func fetchRepositories(") + "\n}",
                "enum BackupPolicy {\n" + backup[backup.index("private static let _settingPrefixes"):backup.index("func availableComponents(")] + "\n}",
                "extension Download {\n" + declaration(production("RyukSign/Backend/Observable/Download.swift"), "func recordAssetHop(") + "\n}",
                "final class DelegateBoundary:NSObject,URLSessionDownloadDelegate,@unchecked Sendable { let owner = Download()\n"
                "enum Outcome {case failed}; func record(_ download:Download,outcome:Outcome,error:Error?){}; func adopt(_ task:URLSessionDownloadTask)->Download? {nil}\n"
                "lazy var _foregroundSession = URLSession(configuration:Wire.configuration,delegate:self,delegateQueue:.main)\n"
                "var _backgroundSession:URLSession { _foregroundSession }; var isAppInBackground=false, downloadActivity:Int?; var finishedDownloadingIDs=Set<String>(); lazy var downloads=[owner]\n"
                "let objectWillChange=ObservableObjectPublisher(); var allActivityDownloads=[String:Int]();func endLiveActivity(){};func releaseKeepAliveIfIdle(){};func endImport(for d:Download){}\n"
                "let resumeStore=DownloadResumeStore(caches:URL(fileURLWithPath:CommandLine.arguments[1]),documents:URL(fileURLWithPath:CommandLine.arguments[1]))\n"
                "var terminal: ((Data?)->Void)?; func handlePackageFile(url:URL,dl:Download)throws {terminal?(try Data(contentsOf:url))}\n"
                "func forceNextProgressUpdate(){};func updateLiveActivity(activeDownloads:[Download]){};func sendCompletionNotification(for d:Download,status:String,alert:DownloadAlert){}\n"
                "func getDownloadTask(by task:URLSessionDownloadTask) -> Download? {owner.task === task ? owner:nil}\n"
                "var altStarts=[URL](), altPrivate=[Bool]();func startDownload(_ download:Download,privateSource:Bool,acquisition:PublicAcquisition?,matches:(Download)->Bool)->Download {altStarts.append(download.url);altPrivate.append(privateSource);return download}\n"
                "func startProgressTimer(){}\n"
                "var started=[URL]();func startDownload(_ download:Download,browserURL:URL?,matches:(Download)->Bool)->Download {started.append(download.url);return download}\n"
                "func showUIErrorMessage(for download:Download,error:NSError) {terminal?(nil)}\n"
                "func sendSystemNotification(title:String,body:String,identifier:String) {}\n"
                + declaration(delegates,"func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection")
                + "\n" + declaration(delegates,"func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge")
                + "\n" + declaration(delegates,"func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo")
                + "\n" + declaration(manager,"func forbidResume(") + "\n" + declaration(manager,"func closeResumeData(")
                + "\n" + declaration(manager,"func startTransfer(")
                + "\n" + declaration(manager,"func cancelDownload(") + "\n" + declaration(manager,"@MainActor func startGitHubDownload(")
                + "\n" + declaration(manager,"func pauseDownload(") + "\n" + declaration(manager,"func saveResumeData(")
                + "\n" + declaration(manager,"func resumeDownload(")
                + "\n" + declaration(manager,"private static func _versionSuffix(")
                + "\n@MainActor " + declaration(manager[manager.index("// MARK: - Source Apps"):],"func startDownload(")
                + "\n" + "\n".join(declaration(delegates,name) for name in ("func pauseForNetworkError(", "func handleFailure(", "private func retry(")) + "\n}",
                "struct ResumeManager { let resumeStore: DownloadResumeStore\n"
                + declaration(manager, "func saveResumeData(") + "\n" + declaration(manager, "func closeResumeData(") + "\n}",
                "enum VersionCheck {\n" + declaration(versions, "static func isNewerVersion(")
                + "\n" + declaration(versions, "static func isNewerGitHubVersion(")
                + "\n" + declaration(versions, "private static func _prerelease(")
                + "\n" + declaration(versions, "private static func _components(") + "\n}"]
        for path in files:
            text = path.read_text()
            for module in ("NimbleJSON", "AltSourceKit", "SwiftUI"):
                text = text.replace(f"import {module}\n", "")
            if path.name in ("RepositoryAuth.swift", "PremiumOrigin.swift"):
                for call in ("SecItemAdd", "SecItemDelete", "SecItemUpdate", "SecItemCopyMatching"):
                    text = text.replace(call + "(", "Keychain." + call + "(")
            if path.name in ("GitHubSources.swift", "PremiumOrigin.swift"):
                text = text.replace("UserDefaults.standard", "fixtureDefaults")
            if path.name == "NBFetchService.swift":
                text = text.replace('Logger(subsystem: "com.ryuksign.network", category: "NBFetchService")', "NetworkLog.shared")
                text = text.replace(", privacy: .public", "")
            if path.name in ("NBFetchService.swift", "DownloadTransport.swift"):
                text = text.replace("URLSessionConfiguration.ephemeral", "Wire.intercept(.ephemeral)")
                text = text.replace("URLSessionConfiguration.default", "Wire.intercept(.default)")
            if mutate and path.name == "AuthRedirectPolicy.swift":
                text = text.replace('"private-token", ', '')
            if asset_mutation == "metadata" and path.name == "DownloadTransport.swift":
                old = "candidates = try RepositoryRequests(primary: RepositoryAttempt(web, cacheable: false))"
                assert text.count(old) == 1
                text = text.replace(old, "lookupPath = []\n" + old)
            if denial_mutation in ("rate", "removed", "malformed") and path.name == "RepositoryAuth.swift":
                old, new = {
                    "rate": ("http.deniesAccess { return true }", "http.permitsAnonymousAttempt { return true }"),
                    "removed": ("var deniesPublication: Bool {", "var deniesPublication: Bool { if (cause as? NBHTTPFailure)?.status == 404 { return false }"),
                    "malformed": ("failure.observedPath = observedPath", "failure.observedPath = []"),
                }[denial_mutation]
                assert text.count(old) == 1
                text = text.replace(old, new)
            if denial_mutation in ("terminal","background","sequence") and path.name == "SourcesViewModel.swift":
                old, new = {
                    "terminal": ("!failure.deniesPublication, let hops", "true, let hops"),
                    "background": ("owner.evidence[item.source] = (sequence, outcome)", "owner.evidence[item.source] = (sequence, self === owner ? outcome : owner.evidence[item.source]?.observation ?? outcome)"),
                    "sequence": ("sequence >= (owner.evidence[item.source]?.sequence ?? 0)", "true"),
                }[denial_mutation]
                assert text.count(old) == 1
                text = text.replace(old, new)
            code.append(text)
        swift = work / "Check.swift"
        swift.write_text("\n".join([BOUNDARIES, *code, CHECKS]))
        binary = work / "check"
        subprocess.run(["swiftc", "-parse-as-library", str(swift), "-o", str(binary)], check=True, timeout=90)
        offsets = []

        class Asset(BaseHTTPRequestHandler):
            def do_GET(self):
                start = self.headers.get("Range")
                if self.path != "/asset" or (start is None and offsets):
                    self.send_error(409)
                    return
                size, prefix = 524288, 65536
                if start is not None and start != f"bytes={prefix}-":
                    self.send_error(416)
                    return
                offsets.append(start)
                self.send_response(206 if start else 200)
                self.send_header("ETag", '"release-1"')
                self.send_header("Accept-Ranges", "bytes")
                self.send_header("Content-Length", str(size - prefix if start else size))
                if start:
                    self.send_header("Content-Range", f"bytes {prefix}-{size-1}/{size}")
                self.end_headers()
                self.wfile.write(b"Z" * (size - prefix if start else prefix))
                if not start:
                    self.connection.settimeout(15)
                    self.connection.recv(1)

            def log_message(self, *_):
                pass

        with ThreadingHTTPServer(("127.0.0.1", 0), Asset) as server:
            thread = Thread(target=server.serve_forever)
            thread.start()
            try:
                result = subprocess.run([str(binary), str(work), f"http://127.0.0.1:{server.server_port}/asset"],
                                        capture_output=True, text=True, timeout=30)
            finally:
                server.shutdown()
                thread.join()
        if asset_mutation:
            reason = {"hop":"withhold denied-hop asset witness","final":"asset trace binds actual final HTTP response","metadata":"credentialed missing metadata withholds fallback witness"}[asset_mutation]
            assert result.returncode == 1 and reason in result.stdout, result
            print("KILLED: asset",asset_mutation)
        elif denial_mutation:
            reason = {"terminal":"terminal 404 settlement","background":"terminal 404 settlement","sequence":"older fetch resurrected denied evidence",
                      "rate":"rate limit settlement","removed":"terminal 404 settlement","malformed":"malformed redirect settlement"}[denial_mutation]
            assert result.returncode == 1 and reason in result.stdout, result
            print("KILLED:", denial_mutation)
        elif mutate:
            assert result.returncode == 1 and "FAIL: cross-origin private token stripped" in result.stdout, result
            print("PASS: removing PRIVATE-TOKEN stripping was detected")
        else:
            print(result.stdout, end="")
            if result.returncode:
                sys.stderr.write(result.stderr)
                result.check_returncode()
            assert offsets == [None, "bytes=65536-"], offsets


if __name__ == "__main__":
    test_github_gitlab_auth(mutate=sys.argv[1:] == ["--mutate-redirect"], denial_mutation=sys.argv[2] if sys.argv[1:2] == ["--mutate-denial"] else None,
                            asset_mutation=sys.argv[2] if sys.argv[1:2] == ["--mutate-asset"] else None)
