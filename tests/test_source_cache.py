"""Production disk-cache/refresh loader with real loopback fetches and private data."""
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import os
import json
import subprocess
import tempfile
import threading
import sys

from test_source_updates import declaration, production, repository, network_sources, SUPPORT
from test_github_gitlab_auth import github_catalog


STUBS = r'''
enum UserAgentSettings { static func value(forSource source:String?) -> String? { nil } }
struct FixtureRegistry: PremiumRegistryStorage {
 let url = Fixture.root.appendingPathComponent("device-registry")
 static var rejectWrites = false
 func read() throws -> Data? {
  do { return try Data(contentsOf:url) }
  catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
 }
 func write(_ data:Data) throws {
  if Self.rejectWrites {throw CocoaError(.fileWriteNoPermission)}
  try data.write(to:url,options:.atomic)
 }
 func delete() throws {
  if Self.rejectWrites {throw CocoaError(.fileWriteNoPermission)}
  do {try FileManager.default.removeItem(at:url)} catch let error as CocoaError where error.code == .fileNoSuchFile {}
 }
}
typealias FetchedResults<T> = ContiguousArray<T>
final class Storage {
 static let shared = Storage()
 var rows = [AltSource](), failSave = false
 func getSources() -> [AltSource] { rows }
 func activateSources(_ repos:[URL:ASRepository],catalogs:[URL],generation:UInt64,operationToken:UUID) throws {
  try saveFixture(.activate(catalogs,generation:generation,operationToken:operationToken),
      witnesses:committedAuthorityRows().witnesses.union(catalogs.compactMap {PremiumOrigin($0)?.key})) {
   if failSave {throw CocoaError(.fileWriteUnknown)}
   rows += repos.keys.filter { url in !rows.contains { $0.sourceURL == url } }.map(AltSource.init)
   for row in rows where row.sourceURL.map(catalogs.contains) == true { row.provenance = "verifiedCatalog" }
  }
 }
 func resetSources(verifiedOnly:Bool) throws {
  try saveFixture(.reset,witnesses:[]) {rows.removeAll { $0.provenance == "verifiedCatalog" }}
 }
 func deleteSource(for source:AltSource) throws {
  let remaining = rows.filter { $0 !== source }
  try saveFixture(.remove,witnesses:Set(remaining.filter {$0.provenance == "verifiedCatalog"}.compactMap {$0.sourceURL.flatMap(PremiumOrigin.init)?.key})) {rows=remaining}
 }
 func withClassifiedSources<T>(_ body:([AltSource], Set<String>)->T) throws -> T {body(rows,[])}
}
enum BackupManifest { struct Source { let identifier:String, name:String?, url:URL, iconURL:URL? } }
struct PublicCatalog {
 static func committed() throws -> Self { Self() }
 func publicPath(_ path: [URL]) -> Bool {
  path.allSatisfy { $0.scheme == "https" && $0.query == nil && $0.fragment == nil && !SourceURLPolicy.unsafe($0) }
 }
 func verifies(_ row: AltSource, repository: ASRepository, path: [URL]) -> Bool {
  path.first == row.sourceURL && path.allSatisfy { $0.scheme == "https" && !SourceURLPolicy.unsafe($0) }
 }
}
final class AltSource: NSObject {
 var provenance:String? = "ordinary"
 static func fetchRequest()->Int {0}
 let iconURL: URL? = nil
 var identifier: String?
 let sourceURL: URL?
 let name: String? = "Fixture"
 init(_ url: URL) { sourceURL = url; identifier = url.lastPathComponent }
}
final class BackgroundTaskManager {
 init(taskName: String, expirationTitle: String, expirationBody: String) {}
 func start() {}
 func stop() {}
}
final class CatalogWire: URLProtocol {
 static var inspect: ((URLSessionTask) -> Void)?
 override class func canInit(with request: URLRequest) -> Bool { request.url?.scheme == "https" }
 override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
 override func startLoading() {
  if ["/premium","/regular"].contains(request.url?.path ?? "") {
   var local = request
   local.url = URL(string:CommandLine.arguments[2])!.appendingPathComponent(request.url!.lastPathComponent)
   URLSession.shared.dataTask(with:local) { data, response, error in
    if let error {self.client!.urlProtocol(self,didFailWithError:error);return}
    self.client!.urlProtocol(self,didReceive:HTTPURLResponse(url:self.request.url!,statusCode:(response as! HTTPURLResponse).statusCode,httpVersion:nil,headerFields:nil)!,cacheStoragePolicy:.notAllowed)
    self.client!.urlProtocol(self,didLoad:data!);self.client!.urlProtocolDidFinishLoading(self)
   }.resume()
   return
  }
  if let inspect = Self.inspect { inspect(task!) }
  let ok = request.value(forHTTPHeaderField:"ryukSignUUID") == "fixture-identity"
  client!.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: ok ? 200 : 403,
    httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
  client!.urlProtocol(self,didLoad:Data(#"{"name":"private","apps":[{"bundleIdentifier":"fixture.private","version":"1","iconURL":"https://feed.example/icon"}]}"#.utf8))
  client!.urlProtocolDidFinishLoading(self)
 }
 override func stopLoading() {}
}
enum RyukSignAPI {
 static let represented = URL(string:"https://feed.example/catalog")!
 static var premiumRegistered: Bool {
  get { PremiumAuthority.contains(represented) }
  set {
   if newValue { try! Storage.shared.grantFixture([represented, URL(string:"https://also.example/a")!]) }
   else { try! Storage.shared.revokeFixture(represented) }
  }
 }
 static var premiumAuth: String? = "authenticated"
 static func catalogURL(for url: URL) -> URL { url }
 static var deviceUUID: String? { premiumAuth }
 static var apiURLsEndpoint = ""
 static func clearPremiumIdentity() { try! PremiumOriginCheck.clearPremiumIdentity() }
 static func isPremiumSource(_ url: URL) -> Bool { premiumRegistered && url.lastPathComponent == "premium" }
 // The loopback cache fixture models the credentialed transport without sending real identifiers.
 static func authHeaders(for url: URL) -> [String: String] {
  guard isPremiumSource(url) else { return [:] }
  var fields = ["Cache-Control": "no-store"]
  fields["ryukSignUUID"] = deviceUUID
  return fields
 }
}
enum PremiumOriginCheck {
 static var apiURLsEndpoint = "", apiValidateEndpoint = ""
 // PRODUCTION_ORIGIN_METHODS
}
enum VaultKeychain {
 static var support = Fixture.root, unavailable = false
 static var rejectAdd = false, competing: Data?
 static var items: [String:Data] = [:]
 static func key(_ query: CFDictionary) -> String {
  let fields = query as NSDictionary
  return (fields[kSecAttrService] as! String) + "/" + (fields[kSecAttrAccount] as! String)
 }
 static func SecItemCopyMatching(_ q: CFDictionary, _ result: UnsafeMutablePointer<CFTypeRef?>) -> OSStatus {
  if unavailable {return errSecInteractionNotAllowed}
  guard let data = items[key(q)] else {return errSecItemNotFound}
  result.pointee = data as CFData; return errSecSuccess
 }
 static func SecItemUpdate(_ q: CFDictionary, _ values: CFDictionary) -> OSStatus {
  if unavailable {return errSecInteractionNotAllowed}
  guard items[key(q)] != nil else {return errSecItemNotFound}
  items[key(q)] = (values as NSDictionary)[kSecValueData] as? Data; return errSecSuccess
 }
 static func SecItemAdd(_ q: CFDictionary, _ result: UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus {
  if CommandLine.arguments.last == "cut-add" { _exit(76) }
  if unavailable {return errSecInteractionNotAllowed}
  if rejectAdd { return errSecInteractionNotAllowed }
  if let competing { items[key(q)] = competing; self.competing = nil }
  guard items[key(q)] == nil else {return errSecDuplicateItem}
  items[key(q)] = (q as NSDictionary)[kSecValueData] as? Data; return errSecSuccess
 }
 static func SecItemDelete(_ q: CFDictionary) -> OSStatus {
  if unavailable {return errSecInteractionNotAllowed}
  items[key(q)] = nil; return errSecSuccess
 }
}
final class FetchLog {
 static let shared = FetchLog()
 private let lock = NSLock()
 private var messages = [String]()
 func error(_ message: String) { lock.withLock { messages.append(message) } }
 func debug(_ message: String) {}
 var errors: [String] { lock.withLock { messages } }
}
extension String {
 static func localized(_ value: String, arguments: CVarArg...) -> String { String(format: value, arguments: arguments) }
}
'''

CHECKS = r'''
@main struct Check {
 static func activationHops(_ task:URLSessionTask) {
  guard let delegate = task.delegate as? CatalogRedirectTrace, let original = task.originalRequest, let url = original.url else {fatalError("missing activation delegate")}
  func hop(_ from:URL,_ target:URL,_ expected:String?) {
   var proposed=original;proposed.url=target
   delegate.urlSession(URLSession.shared,task:task,willPerformHTTPRedirection:HTTPURLResponse(url:from,statusCode:302,httpVersion:nil,headerFields:nil)!,
     newRequest:proposed) {check($0?.url == target && $0?.value(forHTTPHeaderField:"ryukSignUUID") == expected,"activation hop \(target.path)")}
  }
  let same = url.deletingLastPathComponent().appendingPathComponent("safe")
  hop(url,same,"fixture-identity")
  let unsafe = URL(string:same.absoluteString+"?token=secret")!
  hop(same,unsafe,nil)
  hop(unsafe,same,nil)
  hop(same,url,nil)
 }
 static func restart(_ expected: Bool) throws {
  Fixture.defaults.synchronize()
  let p = Process()
  p.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
  p.arguments = Array(CommandLine.arguments[1...2]) + [expected ? "registered" : "unregistered"]
  try p.run(); p.waitUntilExit()
  check(p.terminationStatus == 0, "registry state survived a fresh process")
 }
 static func control(_ base: URL, _ command: String) async throws {
  let (_, response) = try await URLSession.shared.data(from: base.appendingPathComponent(command))
  check((response as? HTTPURLResponse)?.statusCode == 200, "server coordination completed")
 }
 @MainActor static func run() async throws {
  defer { Fixture.defaults.removePersistentDomain(forName: Fixture.defaultsName) }
  VaultKeychain.items["com.ryuksign.deviceuuid/deviceUUID"] = Data("fixture-identity".utf8)
  check(IdentityVault.deviceUUID == "fixture-identity","initial durable identity")
  let base = URL(string: CommandLine.arguments[2])!
  let first = URL(string:"https://feed.example/catalog")!, second = URL(string:"https://FEED.example:443/two")!
  let encoded = URL(string:"https://F%45ED.example:443/%2F?q=A%2BB#view")!
  check(SourceURLPolicy.endpointKey(encoded) == "https://feed.example/%2F?q=A%2BB","decoded host changed catalog path or query identity")
  let idn = PremiumOrigin(URL(string:"HTTPS://H%C3%BCst.example/repo.json")!)
  let asciiKey = "https://xn--hst-hoa.example:443"
  check(idn?.key == asciiKey && PremiumOrigin(URL(string:asciiKey)!) == idn &&
        PremiumOrigin(URL(string:"https://xn--hst-hoa.example/repo.json")!) == idn,"IDN premium origin did not round-trip as punycode")
  for (valid,key) in [("https://[2001:0db8:0:0:0:0:0:000a]/repo.json","https://[2001:db8::a]:443"),
                      ("https://[fe80:0:0:0::1%25EN0]/repo.json","https://[fe80::1%25en0]:443")] {
   let origin = PremiumOrigin(URL(string:valid)!)
   check(origin?.key == key && PremiumOrigin(URL(string:key)!) == origin, "IPv6 premium origin failed round-trip: "+valid)
  }
  for invalid in ["https://[::gggg]/catalog","https://[127.0.0.1]/catalog","https://[a]b/catalog","https://[fe80::1%25]/catalog"] {
   check(SourceURLPolicy.webURL(invalid) == nil,"invalid IPv6 catalog admitted: "+invalid)
  }
  for invalid in ["https://[::1%2525]/","https://[::1%25en%25x]/","https://[::1%25%65n0]/"] {
   check(SourceURLPolicy.webURL(invalid) == nil && PremiumOrigin(URL(string:invalid)!) == nil,"ambiguous or escaped IPv6 zone admitted: "+invalid)
  }
  let httpRow = AltSource(URL(string:"http://feed.example/other")!)
  let portRow = AltSource(URL(string:"https://feed.example:8443/other")!)
  Storage.shared.rows = [httpRow, portRow]
  Fixture.defaults.set(["feed.example"], forKey:"RyukSign.premiumSourceHosts")
  IdentityVault.write(.premiumURLs, try JSONEncoder().encode([first.absoluteString]).base64EncodedString())
  func denied() {
   check(PremiumOriginCheck.authHeaders(for:first)["ryukSignUUID"] == nil, "legacy state must never authorize feed.example")
  }
  denied(); PremiumOriginCheck.migrateIfNeeded(); denied(); PremiumOriginCheck.migrateIfNeeded(); denied()
  try restart(false)
  check(PremiumOriginCheck.getSavedPremiumURLs() == nil && PremiumOriginCheck.hasStoredPremiumButNotLocal,"offer recovery, not local restore")
  PremiumOriginCheck.apiURLsEndpoint = base.appendingPathComponent("api/missing").absoluteString
  do { _ = try await PremiumManager.shared.restore(); check(false,"failed recovery promoted legacy URLs") } catch {}
  denied()
  let backup = BackupPolicy.safeSettings(["RyukSign.appearance":"light", PremiumAuthority.key:["origins":["https://feed.example:443"]],
   "RyukSign.premiumSourceHosts":["feed.example"],"RyukSign.vault.deviceUUID":"stale","RyukSign.vault.premiumURLs":"old",
   "RyukSign.vault.premiumActive":"true","RyukSign.premiumURLs":[first.absoluteString]])
  check(Set(backup.keys) == ["RyukSign.appearance"], "settings export and restore exclude authority and every vault mirror")
  for (k,v) in backup {Fixture.defaults.set(v,forKey:k)}
  denied()
  PremiumOriginCheck.apiURLsEndpoint = base.appendingPathComponent("api/urls").absoluteString
  FixtureRegistry.rejectWrites = true
  do {_ = try await PremiumManager.shared.restore();check(false,"Keychain failure reported success")} catch CocoaError.fileWriteNoPermission {}
  check(Storage.shared.rows.count == 2 && !BackupPolicy.exportableSources().contains { $0.url == first || $0.url == second || $0.url.host == "also.example" },
        "failed grant published exportable premium URLs")
  FixtureRegistry.rejectWrites = false
  Storage.shared.failSave = true
  do {_ = try await PremiumManager.shared.restore();check(false,"failed database save was reported as activation")} catch {}
  denied(); check(PremiumAuthority.roster.isEmpty,"failed transaction persisted recovery roster")
  Storage.shared.failSave = false
  CatalogWire.inspect = activationHops
  let recovered = try await PremiumManager.shared.restore()
  CatalogWire.inspect = nil
  check(recovered == 3 && PremiumOriginCheck.deviceUUID == "fixture-identity","recovery authorized eligible catalogs without a new device identity")
  try restart(true)
  let marker = PremiumAuthority.installationFile
  let originalID = try Data(contentsOf: marker)
  check(try! marker.resourceValues(forKeys:[.isExcludedFromBackupKey]).isExcludedFromBackup == true,"installation marker was backupable")
  try FileManager.default.removeItem(at:marker)
  check(!PremiumOriginCheck.isPremiumSource(first),"missing marker must invalidate cached authority")
  try restart(false)
  try JSONEncoder().encode(UUID()).write(to:marker)
  check(PremiumOriginCheck.authHeaders(for:first)["ryukSignUUID"] == nil,"surviving Keychain authorized a different installation")
  try originalID.write(to:marker)
  check(Fixture.defaults.object(forKey:PremiumAuthority.key) == nil, "activation wrote a backed-up registry")
  let device = FixtureRegistry(), saved = try device.read()!
  try FileManager.default.removeItem(at:device.url)
  Fixture.defaults.set(["origins":["https://feed.example:443"],"roster":[first.absoluteString]],forKey:PremiumAuthority.key)
  try restart(false)
  try device.write(saved)
  for (address, authorized) in [
   ("https://feed.example/catalog", true), ("https://FEED.example:443/download", true),
   ("http://feed.example/catalog", false), ("https://feed.example:8443/catalog", false),
   ("https://other.example/catalog", false), ("https://user@feed.example/catalog",false),
   ("https://feed.example/catalog?access_token=test",false)] {
   let url = URL(string: address)!
   let expected = authorized ? "fixture-identity" : nil
   check(PremiumOriginCheck.authHeaders(for: url)["ryukSignUUID"] == expected, "premium credential origin: " + address)
   var request = URLRequest(url: url)
   request.setValue("stale", forHTTPHeaderField: "ryukSignUUID")
   PremiumOriginCheck.applyAuthHeaders(to: &request)
   check(request.value(forHTTPHeaderField: "ryukSignUUID") == expected, "download credential origin: " + address)
  }
  try Storage.shared.deleteSource(for:Storage.shared.rows.first { $0.sourceURL == first }!)
  check(PremiumOriginCheck.isPremiumSource(first),"second same-origin row keeps access")
  let last = Storage.shared.rows.first { $0.sourceURL == second }!
  FixtureRegistry.rejectWrites = true
  do { try Storage.shared.deleteSource(for:last);check(false,"failed revocation reported deletion success") } catch CocoaError.fileWriteNoPermission {}
  check(Storage.shared.rows.contains(last) && PremiumOriginCheck.isPremiumSource(first),"failed revocation deleted row")
  FixtureRegistry.rejectWrites = false
  let live = try RepositoryRequests(primary: RepositoryAttempt(first,access:.premium("fixture-identity",PremiumAuthority.normal(first)!),
    headers:["ryukSignUUID":"fixture-identity"],cacheable:false))
  for destination in [URL(string:"https://also.example/next")!,second] {
   CatalogWire.inspect = { task in
    let bytes = try! FixtureRegistry().read()!
    if destination == second {try! FixtureRegistry().write(Data("{".utf8))}
    defer {try! FixtureRegistry().write(bytes)}
    var next = task.originalRequest!
    next.url = destination
    (task.delegate as! CatalogRedirectTrace).urlSession(URLSession.shared,task:task,willPerformHTTPRedirection:HTTPURLResponse(url:first,statusCode:302,httpVersion:nil,headerFields:nil)!,newRequest:next) {
     check($0?.url == destination && $0?.value(forHTTPHeaderField:"ryukSignUUID") == nil,"catalog retained without committed target authorization")
    }
   }
   _ = try await live.fetch(ASRepository.self)
  }
  CatalogWire.inspect = nil
  for (target, revoke) in [(second,false),(second,true),(URL(string:"https://feed.example/next?token=secret")!,false)] {
   try Storage.shared.grantFixture([first,second,URL(string:"https://also.example/a")!])
   let request = try RepositoryRequests(primary: RepositoryAttempt(first, access:.premium("fixture-identity",PremiumAuthority.normal(first)!),
       headers:["ryukSignUUID":"fixture-identity"],cacheable:false))
   CatalogWire.inspect = { task in
    if revoke {try! Storage.shared.revokeFixture(second);try! Storage.shared.grantFixture([second])}
    guard let delegate = task.delegate as? CatalogRedirectTrace, var proposed = task.originalRequest else {fatalError("catalog task lacks redirect delegate")}
    proposed.url = target
    delegate.urlSession(URLSession.shared, task:task,willPerformHTTPRedirection:HTTPURLResponse(url:first,statusCode:302,httpVersion:nil,headerFields:nil)!,
      newRequest:proposed) { next in
       check(next?.url == target && next?.value(forHTTPHeaderField:"ryukSignUUID") == ((!revoke && target == second) ? "fixture-identity" : nil),
             revoke ? "revoked catalog redirect retained identity" : "catalog redirect used wrong identity")
    }
   }
   do { _ = try await request.fetch(ASRepository.self); check(!revoke,"stale catalog completed") }
   catch let failure as RepositoryRequests.Failure {check(revoke && (failure.cause as? URLError)?.code == .userCancelledAuthentication,"unexpected catalog failure")}
   CatalogWire.inspect = nil
  }
  try Storage.shared.deleteSource(for:last)
  denied()
  CatalogWire.inspect = activationHops
  let restored = try await PremiumManager.shared.restore()
  CatalogWire.inspect = nil
  check(restored == 3 && PremiumOriginCheck.isPremiumSource(first),"verified roster restores deleted origins")
  let privateID = "https://elsewhere.example/private-id"
  Storage.shared.rows.first { $0.sourceURL == first }!.identifier = privateID
  let favorites = SourcePreferenceKey.favorites.rawValue
  Fixture.defaults.set([privateID,httpRow.identifier!], forKey:favorites)
  try PremiumManager.shared.reset()
  check(Fixture.defaults.stringArray(forKey:favorites) == [privateID,httpRow.identifier!] &&
        BackupPolicy.safeSettings(Fixture.defaults.dictionaryRepresentation())[favorites] as? [String] == [httpRow.identifier!],
        "premium reset left a removed catalog identifier exportable")
  check(Set(Storage.shared.rows.compactMap(\.sourceURL)) == Set([httpRow.sourceURL!,portRow.sourceURL!]),"reset preserves other origins")
  PremiumOriginCheck.migrateIfNeeded(); denied()
  try restart(false)
  let registry = FixtureRegistry()
  let expectedRoster = [first,second,URL(string:"https://also.example/a")!]
  for invalid in ["old namespace","malformed","unsupported","unbound","foreign","duplicate"] {
   for action in ["recover","clear"] {
    _ = try await PremiumManager.shared.recoverFromServer()
    let foreignURL = URL(string:"https://foreign.example/previous")!
    if invalid == "foreign" {try Storage.shared.grantFixture([foreignURL])}
    let raw = try registry.read()!
    var json = try JSONSerialization.jsonObject(with:raw) as! [String:Any]
    switch invalid {
    case "old namespace":
     try raw.write(to:Fixture.root.appendingPathComponent("registry.v1")); try registry.delete()
    case "malformed": try registry.write(Data("{".utf8))
    default:
     if invalid == "unsupported" {json["schemaVersion"]=99}
     if invalid == "unbound" {json.removeValue(forKey:"installationID")}
     if invalid == "foreign" {json["installationID"]=UUID().uuidString}
     if invalid == "duplicate" {let slot=(json["snapshots"] as! [[String:Any]]).last!;json["snapshots"]=[slot,slot]}
     try registry.write(JSONSerialization.data(withJSONObject:json))
    }
    check(!PremiumAuthority.hasOrigins && PremiumAuthority.roster.isEmpty && PremiumOriginCheck.authHeaders(for:first).isEmpty,"invalid envelope granted \(invalid)")
    if action == "recover" {
     do { _ = try await PremiumManager.shared.restore() }
     catch { check(false,"verified recovery failed for invalid record: \(invalid)") }
     check(PremiumAuthority.roster == expectedRoster && !PremiumAuthority.contains(foreignURL),"invalid record polluted verified recovery")
     let stored = try JSONSerialization.jsonObject(with:registry.read()!) as! [String:Any]
     check((stored["snapshots"] as! [Any]).count == 1,"invalid predecessor survived replacement")
     try restart(true)
    } else {
     FixtureRegistry.rejectWrites = true
     do {try PremiumAuthority.clear();check(false,"clear ignored delete failure")} catch CocoaError.fileWriteNoPermission {}
     catch {check(false,"clear parsed invalid predecessor: \(invalid)")}
     FixtureRegistry.rejectWrites = false
     let revision = PremiumAuthority.generation
     do { try PremiumAuthority.clear();try PremiumAuthority.clear() }
     catch { check(false,"clear parsed invalid predecessor: \(invalid)") }
     check(try! registry.read() == nil && PremiumAuthority.generation == revision + 2,"clear did not invalidate empty state")
     try restart(false)
    }
   }
  }
  URLCache.shared = URLCache(memoryCapacity: 1024 * 1024, diskCapacity: 1024 * 1024,
                             directory: Fixture.root.appendingPathComponent("HTTP", isDirectory: true))
  let regular = AltSource(URL(string:"https://public.example/regular")!)
  let premium = AltSource(URL(string:"https://feed.example/premium")!)
  let failure = AltSource(base.appendingPathComponent("failure"))
  let cached = Data(#"{"name":"cached","apps":[{"bundleIdentifier":"fixture","version":"1","iconURL":"https://example.invalid/icon.png"}]}"#.utf8)
  let secret = Data(#"{"name":"previous-account","apps":[{"bundleIdentifier":"private","version":"1","iconURL":"https://example.invalid/icon.png"}]}"#.utf8)
  Fixture.defaults.set(SourceCache.Refresh.manual.rawValue, forKey: SourceCache.refreshKey)
  // The upstream cache hashed the URL alone; filter/query variants cannot be
  // enumerated from the current source rows when a premium registration is reset.
  let oldDirectory = Fixture.root.appendingPathComponent("Sources", isDirectory: true)
  let filename = SHA256.hash(data: Data(premium.sourceURL!.absoluteString.utf8)).map { String(format: "%02x", $0) }.joined() + ".json"
  try FileManager.default.createDirectory(at: oldDirectory, withIntermediateDirectories: true)
  let legacyURL = oldDirectory.appendingPathComponent(filename)
  try secret.write(to: legacyURL)
  RyukSignAPI.premiumRegistered = true
  SourceCache.store(cached, for: premium.sourceURL!)
  check(SourceCache.data(for: premium.sourceURL!) == nil, "premium URL cannot read pre-existing cache bytes")
  SourceCache.store(cached, for: regular.sourceURL!)
  SourceCache.store(cached, for: failure.sourceURL!)
  check(SourceCache.size() > 0, "cache accounts for allocated disk bytes")
  check(!SourceCache.isStale(.distantPast), "manual cache never expires automatically")
  Fixture.defaults.set(SourceCache.Refresh.always.rawValue, forKey: SourceCache.refreshKey)
  check(SourceCache.isStale(Date()), "always refresh ignores age")
  Fixture.defaults.set(SourceCache.Refresh.hourly.rawValue, forKey: SourceCache.refreshKey)
  check(SourceCache.isStale(Date().addingTimeInterval(-7200)) && !SourceCache.isStale(Date().addingTimeInterval(3600)), "hourly refresh honors age")
  Fixture.defaults.set(SourceCache.Refresh.manual.rawValue, forKey: SourceCache.refreshKey)
  let model = SourcesViewModel.shared
  var settled: [Set<AltSource>] = []
  model.beginCheck = { ({ _ in }, {}, { outcomes in
   settled.append(Set(outcomes.compactMap { row, result in if case .verifiedPublic = result { return row }; return nil })); return true
  }) }
  var sawSecret = false
  let observer = model.$sources.sink { sources in
   if sources[premium]?.name == "previous-account" { sawSecret = true }
  }
  await model.fetchSources([regular, premium])
  check(settled == [[]], "cache and credentialed premium successes did not seed any public feed")
  check(model.sources[regular]?.name == "cached", "manual load hydrates regular disk cache")
  check(model.sources[regular]?.apps[0].sourceIdentifier == "regular", "disk-loaded listing receives trusted source identity")
  check(model.sources[premium]?.name == "network" && !sawSecret, "premium fetch never publishes another account's disk cache")
  check(model.sources[premium]?.apps[0].sourceIdentifier == "premium", "network-loaded listing receives trusted source identity")
  await model.fetchSources([regular, premium], refresh: true)
  check(settled.last == [regular], "authoritative network result only, after all batches settle")
  check(model.sources[regular]?.name == "network", "forced refresh bypasses manual cache")
  let regularDisk = try JSONDecoder().decode(ASRepository.self, from: SourceCache.data(for: regular.sourceURL!)!.data)
  check(regularDisk.name == "network", "successful decoded response reaches disk")
  await model.fetchSources([failure], refresh: true)
  check(settled.last == [], "a failed fetch with usable cache cannot seed")
  check(model.sources[failure]?.name == "cached", "failed refresh preserves usable ordinary cache")
  check(model.failedSources.contains(failure), "failed refresh marks the source despite its retained catalog")
  check(SourceCache.data(for: failure.sourceURL!)?.data == cached, "failed decoding cannot poison disk cache")
  check(model.sources[regular] == nil && model.sources[premium] == nil, "removed sources disappear")
  await model.fetchSources([failure], refresh: true)
  check(model.sources[failure]?.name == "network" && !model.failedSources.contains(failure),
        "successful retry replaces the stale catalog and clears the source failure")
  Fixture.defaults.set(false, forKey: SourceCache.enabledKey)
  SourceCache.store(cached, for: regular.sourceURL!)
  await model.fetchSources([regular], refresh: true)
  check(model.sources[regular]?.name == "network" && SourceCache.data(for: regular.sourceURL!)?.data == cached, "disabled cache neither reads nor writes disk")
  Fixture.defaults.set(true, forKey: SourceCache.enabledKey)
  await model.refreshStale([premium])
  check(model.sources[premium]?.name == "network", "foreground stale refresh includes premium sources")
  try await control(base, "arm-failure")
  let beforeOverlap = settled.count
  let sameAuthRefresh = Task { await model.fetchSources([premium], refresh: true) }
  try await control(base, "pending")
  var overlapping: Task<Void,Never>!
  await withCheckedContinuation { (entered: CheckedContinuation<Void,Never>) in
   overlapping = Task { @MainActor in entered.resume(); await model.fetchSources([premium],refresh:true) }
  }
  check(model.sources[premium]?.name == "network", "same-auth catalog stays visible while refresh is pending")
  try await control(base, "release")
  await sameAuthRefresh.value
  await overlapping.value
  check(settled.count == beforeOverlap + 1, "overlapping checks share a single settled observation")
  check(model.sources[premium]?.name == "network", "same-auth failed refresh retains usable memory catalog")

  try await control(base, "arm-success")
  let oldAccountRefresh = Task { await model.fetchSources([premium], refresh: true) }
  try await control(base, "pending")
  var watchOldAccount = false
  var republishedOldAccount = false
  let accountObserver = model.$sources.sink {
   if watchOldAccount && $0[premium]?.name == "network" { republishedOldAccount = true }
  }
  RyukSignAPI.premiumAuth = "changed"
  watchOldAccount = true
  let removed = Task { @MainActor in
   for await snapshot in model.$sources.values {
    if snapshot[premium] == nil { return }
   }
  }
  let changedAccountRefresh = Task { await model.refreshStale([premium]) }
  await removed.value
  check(model.sources[premium] == nil, "changed-auth catalog is discarded before the previous request finishes")
  try await control(base, "release")
  await oldAccountRefresh.value
  await changedAccountRefresh.value
  check(!republishedOldAccount && model.sources[premium]?.name == "network-changed",
        "old in-flight response cannot republish another account's catalog")
  accountObserver.cancel()

  try await control(base, "arm-success")
  let beforeReset = Task { await model.fetchSources([premium], refresh: true) }
  try await control(base, "pending")
  RyukSignAPI.premiumRegistered = false
  check(PremiumAuthority.hasOrigins,"another origin remains enabled during revocation")
  check(model.sources[premium] == nil, "reset clears the private catalog without waiting for a fetch")
  RyukSignAPI.premiumRegistered = true
  try await control(base, "release")
  await beforeReset.value
  check(model.sources[premium] == nil, "reactivation with the same credential rejects the pre-reset response")

  RyukSignAPI.premiumAuth = nil
  await model.refreshStale([premium])
  check(model.sources[premium] == nil, "sign-out and rejected anonymous refresh retain no private catalog")
  // A failed database deletion leaves the row in the next ordinary load.
  RyukSignAPI.premiumRegistered = false
  let request = URLRequest(url: premium.sourceURL!)
  let cache = URLCache.shared
  let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
  cache.storeCachedResponse(CachedURLResponse(response: response, data: secret), for: request)
  check(cache.cachedResponse(for: request)?.data == secret, "seeded a legacy URLSession cache entry")
  RyukSignAPI.clearPremiumIdentity()
  await model.refreshStale([premium])
  check(!sawSecret && model.sources[premium] == nil, "reset with a surviving ordinary row cannot hydrate a legacy authenticated response")
  check(!FileManager.default.fileExists(atPath: legacyURL.path) &&
        !FileManager.default.fileExists(atPath: SourceCache.directory.appendingPathComponent(filename).path),
        "neither legacy nor refreshed premium bytes persist in the source cache")
  check(cache.cachedResponse(for: request) == nil, "logout purges shared URL cache from previous builds")

  RyukSignAPI.premiumRegistered = true
  RyukSignAPI.premiumAuth = "activation"
  let activated = await FR.fetchRepositories(from: [premium.sourceURL!])
  check(activated.first?.data.name == "network-activation", "activation fetch uses authenticated network response")
  check(cache.cachedResponse(for: request) == nil, "activation did not populate shared URL cache")
  let recovery = base.appendingPathComponent("api/urls")
  RyukSignAPI.apiURLsEndpoint = recovery.absoluteString
  check(cache.cachedResponse(for: URLRequest(url: recovery)) == nil, "recovery URL list did not populate shared URL cache")
  let errors = FetchLog.shared.errors
  check(errors.contains { $0.contains("HTTP 401") } && errors.contains { $0.contains("PARSE FAIL") },
        "HTTP and decoding failures retain diagnostics")
  check(!errors.contains { $0.contains("private-response-marker") }, "HTTP and decoding error logs exclude response bodies")
  check(model.isFinished, "loader returns to idle")
  observer.cancel()
  SourceCache.clear()
  check(SourceCache.data(for: regular.sourceURL!) == nil && SourceCache.size() == 0, "clear removes cached source bytes")
  print("PASS: disk hydration and refresh; premium disk exclusion; same-auth pending/failure retention; changed-auth immediate invalidation; stale-response rejection; sign-out")
 }
 @MainActor static func identity(_ mode:String) async throws {
  let id = "com.ryuksign.deviceuuid/deviceUUID", a = Data("fixture-identity".utf8)
  let file = Fixture.root.appendingPathComponent("RyukSign/identity.json")
  let fm = FileManager.default, hint = "RyukSign.vault.deviceUUID"
  try fm.createDirectory(at:file.deletingLastPathComponent(),withIntermediateDirectories:true)
  func seed(_ value:String) throws { try JSONEncoder().encode(["deviceUUID":value,"premiumActive":"true"]).write(to:file) }
  switch mode {
  case "locked":
   VaultKeychain.items[id] = a; VaultKeychain.unavailable = true
   let base = URL(string:CommandLine.arguments[2])!
   PremiumOriginCheck.apiURLsEndpoint = base.appendingPathComponent("identity/recover").absoluteString
   PremiumOriginCheck.apiValidateEndpoint = base.appendingPathComponent("identity/redeem").absoluteString
   do { _ = try await PremiumManager.shared.redeem(key:"fixture"); check(false,"locked redeem") } catch PremiumManager.PremiumError.noDeviceID {}
   do { _ = try await PremiumManager.shared.recoverFromServer(); check(false,"locked recover") } catch PremiumManager.PremiumError.noDeviceID {}
   check((try! CredentialEpoch.read()) == 0 && !fm.fileExists(atPath:file.path) && Fixture.defaults.string(forKey:hint) == nil,"locked lookup never fences or writes")
   VaultKeychain.unavailable = false
   _ = try? await PremiumManager.shared.redeem(key:"fixture"); _ = try? await PremiumManager.shared.recoverFromServer()
   check(IdentityVault.deviceUUID == "fixture-identity","unlock reuses exact authority")
   VaultKeychain.unavailable = true
   check(IdentityVault.deviceUUID == nil,"warm lookup requires live authority")
   do { _ = try await PremiumManager.shared.redeem(key:"fixture"); check(false,"locked warm redemption") } catch PremiumManager.PremiumError.noDeviceID {}
  case "file":
   try seed("from-file"); Fixture.defaults.set("stale",forKey:hint); VaultKeychain.rejectAdd = true
   check(IdentityVault.deviceUUID == nil,"mirror-only identity cannot redeem")
   VaultKeychain.rejectAdd = false
   check(IdentityVault.deviceUUID == "from-file" && VaultKeychain.items[id] == Data("from-file".utf8) && (try! CredentialEpoch.read()) == 2,"each file adoption attempt fenced before use")
  case "adoption-cut":
   try seed("from-file")
   let child = Process(); child.executableURL = URL(fileURLWithPath:CommandLine.arguments[0])
   child.arguments = [Fixture.root.path,CommandLine.arguments[2],"cut-add"]; try child.run(); child.waitUntilExit()
   check(child.terminationStatus == 76 && (try! CredentialEpoch.read()) == 1,"adoption fenced before add")
  case "cut-add": _ = IdentityVault.deviceUUID
  case "duplicate-conflict":
   try seed("other"); VaultKeychain.competing = a
   let bytes = try Data(contentsOf:file)
   check(IdentityVault.deviceUUID == nil && (try! Data(contentsOf:file)) == bytes && VaultKeychain.items[id] == a && Fixture.defaults.object(forKey:hint) == nil,"duplicate preserves competing file identity")
  case "duplicate":
   VaultKeychain.competing = a
   check(IdentityVault.deviceUUID == "fixture-identity" && VaultKeychain.items[id] == a,"duplicate install adopts winner")
  case "corrupt":
   let bytes = Data(#"{"premiumActive":"true","deviceUUID":"#.utf8); try bytes.write(to:file)
   check(IdentityVault.deviceUUID == nil && (try! Data(contentsOf:file)) == bytes && (try! CredentialEpoch.read()) == 0,"corrupt mirror left untouched")
  case "conflict":
   try seed("other"); VaultKeychain.items[id] = a
   check(IdentityVault.deviceUUID == nil && (try! JSONDecoder().decode([String:String].self,from:Data(contentsOf:file)))["deviceUUID"] == "other" && VaultKeychain.items[id] == a,"conflict preserves both")
  case "bad-file-authority":
   VaultKeychain.items[id] = a
   let hints = Data(#"{"premiumActive":"true"}"#.utf8)
   try hints.write(to:file)
   try fm.setAttributes([.immutable:true],ofItemAtPath:file.path)
   defer {try! fm.setAttributes([.immutable:false],ofItemAtPath:file.path)}
   check(IdentityVault.deviceUUID == "fixture-identity" && (try! Data(contentsOf:file)) == hints,"keychain authority survives unavailable mirror")
   let child = Process(); child.executableURL = URL(fileURLWithPath:CommandLine.arguments[0])
   child.arguments = [Fixture.root.path,CommandLine.arguments[2],"authority-cold"]
   try child.run(); child.waitUntilExit(); check(child.terminationStatus == 0,"cold authority survives failed repair")
  case "authority-cold":
   VaultKeychain.items[id] = a
   check(IdentityVault.deviceUUID == "fixture-identity" && (try! CredentialEpoch.read()) == 0,"cold Keychain identity after mirror failure")
  default: fatalError()
  }
 }
 static func main() async {
  PremiumAuthority.installationFile = Fixture.root.appendingPathComponent("installation/id")
  PremiumAuthority.storage = FixtureRegistry()
  if CommandLine.arguments.count == 4 {
   if !["registered","unregistered"].contains(CommandLine.arguments[3]) {
    do { try await identity(CommandLine.arguments[3]) } catch { print("FAIL: \(error)"); exit(1) }
    return
   }
   let active = CommandLine.arguments[3] == "registered"
   let url = URL(string:"https://feed.example/catalog")!
   check((PremiumOriginCheck.authHeaders(for:url)["ryukSignUUID"] != nil) == active,"startup authority before migration")
   let selected = ["https://feed.example/catalog","https://FEED.example:443/two","https://also.example/a"]
   check(PremiumAuthority.roster.map(\.absoluteString) == (active ? selected : []),"startup explicit recovery roster")
   PremiumOriginCheck.migrateIfNeeded()
   check(PremiumOriginCheck.isPremiumSource(url) == active,"startup authority after migration")
   return
  }
  DispatchQueue.global().asyncAfter(deadline: .now() + 20) {
   print("FAIL: cache fixture event deadline"); exit(1)
  }
  do { try await run() }
  catch { print("FAIL: \(error)"); exit(1) }
 }
}
'''


def identity_retry(vault, failure=None):
    from test_publication import sources
    exercise = r'''
@main struct RetryPublication {
 @MainActor static func main() async throws {
  VaultKeychain.rejectAdd = true
  check(IdentityVault.deviceUUID == nil,"unconfirmed candidate never cached")
  let publicationEpoch = try CredentialEpoch.read()
  check(publicationEpoch == 1 && Fixture.defaults.object(forKey:"RyukSign.vault.deviceUUID") == nil &&
        !FileManager.default.fileExists(atPath:Fixture.root.appendingPathComponent("RyukSign/identity.json").path),"failed add installed a mirror")
  let row = AltSource("Retry","https://retry.example/catalog"), asset = URL(string:"https://retry.example/app")!
  Storage.shared.rows = [row]
  UIApplication.shared.applicationState = .background
  Fixture.defaults.set(true,forKey:PublicationConsent.Channel.news.rawValue)
  let controller = PublicationController()
  for stories in [[],["visible"]] {
   let repo = try TransactionChecks.repo(row,"2",stories,asset:asset)
   _ = await controller.beginCheck().settle([row:.verifiedPublic(repo,[row.sourceURL!])])
  }
  await controller.drained()
  let center = UNUserNotificationCenter.current()
  guard let alert = center.delivered.values.first, case let .news(token) = LocalIntent.alert(alert.identifier) else {
   check(false,"missing intervening publication"); return
  }
  let before = PublicationController(); await before.coldLaunch()
  check(before.resolve(token) != nil && TransactionChecks.widget != nil,"intervening publication valid before retry")
  VaultKeychain.rejectAdd = false
  check(IdentityVault.deviceUUID != nil,"retry installed identity")
  let after = PublicationController(); await after.coldLaunch()
  check(after.resolve(token) == nil && TransactionChecks.widget == nil && center.pending[alert.identifier] == nil &&
        center.delivered[alert.identifier] == nil && (try! CredentialEpoch.read()) > publicationEpoch,"identity retry invalidates intervening publication")
 }
}
'''
    code = sources(exercises="\n".join([declaration(STUBS, "enum VaultKeychain"), vault, exercise]))
    with tempfile.TemporaryDirectory(prefix="ryuksign-identity-retry-") as directory:
        work = Path(directory)
        swift, binary = work / "Retry.swift", work / "retry"
        swift.write_text(code)
        subprocess.run(["swiftc", "-parse-as-library", str(swift), "-o", str(binary)], check=True, timeout=90)
        run = subprocess.run([str(binary), directory], capture_output=True, text=True, timeout=25,
                             env={**os.environ, "CFFIXED_USER_HOME":directory})
        if failure:
            assert run.returncode == 1 and failure in run.stdout, run
            print("KILLED:", failure)
        else:
            assert run.returncode == 0, run
            print("PASS: successful Keychain retry invalidates intervening widget, news route and alert")


def test_source_cache(mutate=False, cached_settlement=False, epoch_mutation=False, vault_mutation=None):
    requests = []
    pending = threading.Event()
    release = threading.Event()
    held_response = None

    class Handler(BaseHTTPRequestHandler):
        def do_POST(self):
            data = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            requests.append((self.path, data["device_uuid"], None))
            self.send_error(404)

        def do_GET(self):
            nonlocal held_response
            if self.path in ("/arm-failure", "/arm-success"):
                pending.clear()
                release.clear()
                held_response = self.path == "/arm-failure"
                self.send_response(200)
                self.end_headers()
                return
            if self.path == "/pending":
                self.send_response(200 if pending.wait(10) else 504)
                self.end_headers()
                return
            if self.path == "/release":
                release.set()
                self.send_response(200)
                self.end_headers()
                return
            requests.append((self.path, self.headers.get("ryukSignUUID"), self.headers.get("Cache-Control")))
            fail = self.path == "/failure" and sum(p == "/failure" for p, _, _ in requests) == 1
            if self.path == "/premium" and held_response is not None:
                fail = held_response
                held_response = None
                pending.set()
                if not release.wait(10):
                    self.send_response(504)
                    self.end_headers()
                    return
            auth = self.headers.get("ryukSignUUID")
            name = "network" if self.path != "/premium" or auth == "authenticated" else "network-" + (auth or "anonymous")
            body = (b"private-response-marker" if fail or (self.path == "/premium" and auth is None) else json.dumps({
                "name": name, "apps": [{"bundleIdentifier": "fixture", "version": "2",
                                       "iconURL": "https://example.invalid/icon.png"}],
            }).encode())
            self.send_response(401 if self.path == "/premium" and auth is None else 200)
            if self.path == "/api/urls":
                body = json.dumps({"urls": [{"url": u} for u in ["https://feed.example/catalog",
                    "https://FEED.example:443/two","https://also.example/a","http://ignored.example/"]]}).encode()
            self.send_header("Cache-Control", "no-store" if self.path == "/failure" else "public, max-age=86400")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, *args):
            pass

    cache = production("RyukSign/Backend/Observable/SourceCache.swift", ("NimbleExtensions",)).replace(
        "URL.cachesDirectory", "Fixture.root")
    model = production("RyukSign/Views/Sources/SourcesViewModel.swift", ("AltSourceKit", "NimbleJSON", "SwiftUI"))
    if cached_settlement:
        anchor = "items[hit.index].cachedAt = hit.date"
        assert model.count(anchor) == 1
        model = model.replace(anchor, anchor + "\nowner.evidence[source] = (sequence, .verifiedPublic(hit.repo,[items[hit.index].endpoint])); observations[source] = owner.evidence[source]?.observation")
    fetch = production("NimbleKit/Sources/NimbleJSON/NBFetchService.swift").replace(
        'Logger(subsystem: "com.ryuksign.network", category: "NBFetchService")', 'FetchLog.shared'
    ).replace(", privacy: .public", "")
    api = production("RyukSign/Utilities/RyukSignAPI.swift")
    methods = api[api.index("static var deviceUUID:"):api.index("@MainActor\n\tstatic func catalogURL(")] + declaration(api,"static func applyAuthHeaders(")
    if mutate:
        methods = methods.replace("PremiumAuthority.contains(url)", 'PremiumAuthority.contains(url) || (UserDefaults.standard.stringArray(forKey: premiumSourcesKey) ?? []).contains(url.host ?? "")')
    stubs = STUBS.replace("// PRODUCTION_ORIGIN_METHODS", "\n".join([methods, declaration(api,"struct URLsResponse:"), declaration(api,"struct ErrorResponse:")]))
    premium_manager = production("RyukSign/Backend/Observable/PremiumManager.swift",("AltSourceKit","NimbleJSON")).replace("RyukSignAPI.","PremiumOriginCheck.")
    fetch = fetch.replace("configuration.urlCache = nil","configuration.protocolClasses = [CatalogWire.self]\nconfiguration.urlCache = nil")
    fetch = fetch.replace("let configuration = URLSessionConfiguration.default","let configuration = URLSessionConfiguration.default\nconfiguration.protocolClasses = [CatalogWire.self]")
    backup = production("RyukSign/Backend/Observable/BackupManager.swift")
    backup = production("RyukSign/Backend/Storage/SourceClassification.swift") + "\n@MainActor enum BackupPolicy {\n"+backup[backup.index("private static let _settingPrefixes"):backup.index("func availableComponents(")]+"\n"+declaration(backup,"static func safeSettings(")+"\n"+declaration(backup,"static func exportableSources(")+"\n"+declaration(backup,"private static func backupClassification(")+"\n}"
    origin = declaration(production("RyukSign/Utilities/ImportVerification.swift"),"struct ImportExpectation:") + "\n" + declaration(production("RyukSign/Backend/Storage/AppOrigins.swift"),"struct AppOrigin:")
    activation = declaration(production("RyukSign/Utilities/FR.swift"), "static func fetchRepositories(")
    helpers = production("RyukSign/Extensions/FileManager+documents.swift")
    start = helpers.index("\tfunc allocatedSize(")
    end = helpers.index("\n\t/// Best-effort", start)
    allocated_size = "extension FileManager {\n" + helpers[start:end] + "\n}"
    github = declaration(production("RyukSign/Backend/GitHub/GitHubClient.swift"),"struct GitHubRepository:")
    vault = production("RyukSign/Utilities/IdentityVault.swift").replace("URL.applicationSupportDirectory", "VaultKeychain.support")
    for call in ("SecItemUpdate", "SecItemAdd", "SecItemCopyMatching", "SecItemDelete"):
        vault = vault.replace(call + "(", "VaultKeychain." + call + "(")
    if epoch_mutation or vault_mutation:
        anchor, replacement, case, reason = {
            "epoch": ("try CredentialEpoch.advance()", "if pending?.value != candidate { try CredentialEpoch.advance() }","retry","identity retry invalidates intervening publication"),
            "locked": ("if status == errSecItemNotFound { return nil }","if status != errSecSuccess { return nil }","locked","locked lookup never fences"),
            "mirror": ("candidate = recovery","return recovery","file","mirror-only identity cannot redeem"),
            "duplicate": ("return confirm(winner)","_ = VaultKeychain.SecItemUpdate(query(identity) as CFDictionary,[kSecValueData:Data(candidate.utf8)] as CFDictionary); return confirm(candidate)","duplicate","duplicate install adopts winner"),
            "cache": ("let status = add(identity, candidate)","return candidate\nlet status = add(identity, candidate)","retry","unconfirmed candidate never cached"),
            "warm": ("if let existing = try lookup(identity)", "if let mirrored = defaults(identity) { return mirrored }; if let existing = try lookup(identity)", "locked","warm lookup requires live authority"),
            "conflict": ("return confirm(winner)", "return winner", "duplicate-conflict", "duplicate preserves competing file identity"),
            "adoption": ("try CredentialEpoch.advance()", "if recovery == nil { try CredentialEpoch.advance() }","adoption-cut","adoption fenced before add"),
        }["epoch" if epoch_mutation else vault_mutation]
        assert vault.count(anchor) == 1
        vault = vault.replace(anchor, replacement)
        if case == "retry":
            identity_retry(vault, failure=reason)
            return
    elif not cached_settlement and not mutate:
        identity_retry(vault)
    checker = production("RyukSign/Backend/Observable/AppUpdateChecker.swift")
    github += "\nenum AppUpdateChecker {\n" + "\n".join(declaration(checker,name) for name in
              ("static func isNewerVersion(", "private static func _prerelease(", "private static func _components(")) + "\n}"
    program = "\n".join([SUPPORT, repository(), (Path(__file__).parent / 'premium_commit_point.swift').read_text(), vault, stubs, premium_manager, origin, backup, github, github_catalog(), *network_sources(), "enum FR {\n@MainActor " + activation + "\n}",
                         allocated_size, cache, fetch, model, CHECKS])
    program = program.replace("UserDefaults.standard", "Fixture.defaults").replace(
        '"source-fixture-" + UUID().uuidString', '"source-fixture-" + root.deletingLastPathComponent().lastPathComponent + "-" + root.lastPathComponent')
    program = program.replace('Logger(subsystem: "com.ryuksign.network", category: "RepositoryRequests")', 'FetchLog.shared').replace(", privacy: .public", "")
    server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    thread = threading.Thread(target=server.serve_forever)
    thread.start()
    try:
        with tempfile.TemporaryDirectory(prefix="ryuksign-source-cache-") as directory:
            work = Path(directory)
            env = dict(os.environ, CLANG_MODULE_CACHE_PATH=str(work / "modules"),
                       CFFIXED_USER_HOME=str(work), PYTHONDONTWRITEBYTECODE="1")
            (work / "check.swift").write_text(program)
            subprocess.run(["swiftc", "-swift-version", "5", "-parse-as-library",
                            "-module-cache-path", str(work / "modules"), str(work / "check.swift"),
                            "-o", str(work / "check")], check=True, env=env, timeout=90)
            command = [str(work / "check"), str(work), f"http://127.0.0.1:{server.server_port}"]
            if epoch_mutation or vault_mutation:
                run = subprocess.run(command + [case], text=True, capture_output=True, env=env, timeout=25)
                assert run.returncode == 1 and reason in run.stdout, run
                print("KILLED:", reason)
                return
            if cached_settlement or mutate:
                run = subprocess.run(command, text=True, capture_output=True, env=env, timeout=25)
                reason = "legacy state must never authorize" if mutate else "cache and credentialed premium successes did not seed"
                assert run.returncode == 1 and reason in run.stdout, run
                print("KILLED:", reason)
                return
            subprocess.run(command, check=True, env=env, timeout=25)
            for case in ("locked","file","duplicate","corrupt","conflict","bad-file-authority","adoption-cut","duplicate-conflict"):
                case_root = work/case; case_root.mkdir()
                subprocess.run([command[0],str(case_root),command[2],case], check=True, env=env, timeout=25)
        assert [(p,a) for p,a,_ in requests if p.startswith("/identity/")] == [("/identity/redeem","fixture-identity"),("/identity/recover","fixture-identity")]
        assert all(auth is None for path, auth, _ in requests if path not in ("/premium", "/api/urls", "/api/missing","/identity/redeem","/identity/recover")), requests
        assert ("/api/urls", "fixture-identity", "no-store") in requests, requests
        assert any(auth == "activation" and policy == "no-store" for _, auth, policy in requests), requests
    finally:
        release.set()
        server.shutdown()
        server.server_close()
        thread.join()


if __name__ == "__main__":
    test_source_cache("--mutate-legacy" in sys.argv, "--mutate-cache-settlement" in sys.argv, "--mutate-epoch" in sys.argv,
                      sys.argv[-1] if "--mutate-vault" in sys.argv else None)
