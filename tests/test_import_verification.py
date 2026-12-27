"""Run the Swift verifier and retirement decision on private, on-disk app bundles."""
from pathlib import Path
import subprocess
import tempfile

from test_import_database_lifecycle import declaration


ROOT = Path(__file__).resolve().parents[1]
HANDLERS = ROOT / "RyukSign/Utilities/Handlers"


def test_import_verification():
    archive = (HANDLERS / "ArchiveExtraction.swift").read_text()
    storage = (HANDLERS / "AppFileHandler.swift").read_text()
    signer = (HANDLERS / "SigningHandler.swift").read_text()
    observable = ROOT / "RyukSign/Backend/Observable"
    offload = (observable / "AppOffload.swift").read_text()
    history = (observable / "InstallHistory.swift").read_text()
    origins = (ROOT / "RyukSign/Backend/Storage/AppOrigins.swift").read_text().replace("URL.applicationSupportDirectory", "URL(fileURLWithPath: CommandLine.arguments[1])")
    fixture = r'''
import Foundation
import OSLog
extension Logger { static let signing = Logger(subsystem:"fixture", category:"signing") }
enum Archive { static func validateRelocatableDirectory(_ app: URL) throws {} }
enum ArchiveExtraction {
''' + declaration(archive, "struct MainAppCountError:") + "\n" + declaration(archive, "static func retainedApp(") + r'''
}
protocol AppInfoPresentable: AnyObject {
 var uuid: String? { get }; var identifier: String? { get }; var version: String? { get }; var isSigned: Bool { get }; var date: Date? { get }
}
class Row: AppInfoPresentable {
 let uuid: String? = UUID().uuidString
 var date: Date? = .distantPast
 var identifier: String? = "org.fixture"; var version: String?; var isSigned: Bool { self is Signed }
 init(_ version: String) { self.version = version }
}
class Signed: Row { static func fetchRequest() -> Signed.Type { Self.self } }
class Imported: Row { static func fetchRequest() -> Imported.Type { Self.self } }
@MainActor final class Storage {
 static let shared = Storage()
 let root = URL(fileURLWithPath: CommandLine.arguments[1])
 var rows = [Row](); var isReady = true; var hasChanges = false; var context: Storage { self }
 func fetch<T: Row>(_ type: T.Type) throws -> [T] { rows.compactMap { $0 as? T } }
 func getUuidDirectory(for row: AppInfoPresentable) -> URL? { root.appendingPathComponent(row.uuid!) }
 func getAppDirectory(for row: AppInfoPresentable) -> URL? { getUuidDirectory(for: row)?.appendingPathComponent("Test.app") }
 func deleteApps(_ selected: [AppInfoPresentable]) {
  rows.removeAll { row in selected.contains { $0 === row } }
 }
 func addSigned(uuid: String, certificate: String?, appName: String?, appIdentifier: String?, originalAppIdentifier: String?,
                appVersion: String?, appIcon: String?, appDescription: String?, completion: (Result<Signed,Error>) -> Void) {
  completion(.success(rows.first { $0.uuid == uuid } as! Signed))
 }
}
struct Queued { let base: Row }
@MainActor class InstallQueue { static let shared = InstallQueue(); var apps = [Queued]() }
enum BatchJobRunner { static let protectedAppIDs = Set<String>() }
''' + declaration(storage, "@MainActor enum LibraryReplacement").replace("UserDefaults.standard", "fixtureDefaults") + r'''
class Download {
 enum Action { case keep, sign, install; static let current = Self.keep }; var action: Action?; var isCancelled = false
 var iconURL: URL?, origin: AppOrigin?, expectation: ImportExpectation?
 let url = URL(string:"https://example.org/app.ipa")!, onlyArchiving = false
''' + declaration((observable / "Download.swift").read_text(), "var libraryOrigin:") + r'''
}
@MainActor final class Import {
 let _uuid: String, _download: Download?
 let addToDatabase: () throws -> AppInfoPresentable
 init(_ row: Row, _ download: Download?, save: @escaping () throws -> AppInfoPresentable) {
  _uuid = row.uuid!; _download = download; addToDatabase = save
 }
''' + declaration(storage, "@MainActor func register(") + r'''
}
struct Options { enum Mode { case `default`, onlyModify }; var signingOption: Mode }
extension Bundle { var name: String? { nil }; var version: String? { nil }; var iconFileName: String? { nil } }
extension FileManager { func getPath(in dir: URL, for ext: String) -> URL? { dir.appendingPathComponent("Test.app") } }
enum SigningFileHandlerError: Error { case appNotFound }
enum PublicAcquisition { static func copy(from: String?, to: String) {} }
''' + origins + "\n" + declaration(history, "struct InstallRecord:") + r'''
extension AppInfoPresentable { var name: String? { "Test" }; var originalIdentifier: String? { identifier } }
struct Certificate { let nickname: String? }
struct Source { let identifier: String?, name: String?, sourceURL: URL? }
extension Storage {
 func getCertificate(from app: AppInfoPresentable) -> Certificate? { nil }
 func getSources() -> [Source] { [] }
}
enum Toast { static func error(_ error: String) { fatalError(error) } }
struct OffloadedError: Error {}
extension String { static func localized(_ value: String) -> String { value } }
@MainActor class DownloadManager {
 static let shared = DownloadManager()
 var latest: Download?
 func startDownload(from url: URL, appName: String?, origin: AppOrigin, expectation: ImportExpectation? = nil) -> Download {
  let download = Download(); download.expectation = expectation; latest = download; return download
 }
}
@MainActor class Redownload {
 static let _iconName = "icon", _limit = 500
 var records = [InstallRecord]()
 var _icons: Redownload { self }
 var objectWillChange: Redownload { self }
 func send() {}
 func remove(_ ids: [String]) {}
 func save(from: URL, for id: String, completion: () -> Void) {}
 func iconURL(for record: InstallRecord) -> URL { Storage.shared.root }
 func _save() {}
''' + "\n".join([declaration(offload, "func download("), declaration(offload, "private func _origin("),
                  declaration(offload, "nonisolated private static func _icon("), declaration(history, "func record("),
                  declaration(history, "func redownload(")]) + r'''
}
@MainActor final class Sign {
 let _fileManager = FileManager.default, _uuid: String, _app: Row, _options: Options
 let appCertificate: String? = nil, _originalBundleIdentifier: String? = nil, _appDescription: String? = nil
 var _didAddToDatabase = false; var signedApp: Signed?
 init(_ input: Row, _ output: Signed, _ mode: Options.Mode) {
  _app = input; _uuid = output.uuid!; _options = Options(signingOption:mode)
 }
 func _directory() async throws -> URL { Storage.shared.root.appendingPathComponent(_uuid) }
''' + declaration(signer, "func addToDatabase()") + "\n" + declaration(signer, "@MainActor func commitDurableOutput(") + r'''
}
let suite = "org.fixture.import-verification." + UUID().uuidString
let fixtureDefaults = UserDefaults(suiteName: suite)!
@main struct Check {
 @MainActor static func main() async throws {
  let s = Storage.shared, fm = FileManager.default
  let ipa = s.root.appendingPathComponent("archive")
  try Data("abc".utf8).write(to: ipa)
  let digest = "BA7816BF8F01CFEA414140DE5DAE2223B00361A396177A9CB410FF61F20015AD"
  try ImportVerification.verifyBytes(ipa, expected: digest)
  for bad in ["broken", String(repeating: "0", count: 64)] {
   do { try ImportVerification.verifyBytes(ipa, expected: bad); fatalError("Accepted bad SHA-256") }
   catch let notice as VerificationNotice { precondition(notice.rejected) }
  }
  let app = s.root.appendingPathComponent("Fixture.app")
  try fm.createDirectory(at: app.appendingPathComponent("PlugIns/Widget.appex"), withIntermediateDirectories: true)
  let retained = try ArchiveExtraction.retainedApp(in: s.root)
  precondition(retained.lastPathComponent == "Fixture.app")
  try fm.createDirectory(at: s.root.appendingPathComponent(".second.app"), withIntermediateDirectories: false)
  do { _ = try ArchiveExtraction.retainedApp(in: s.root); fatalError("Accepted ambiguous Payload") }
  catch is ArchiveExtraction.MainAppCountError {}
  func plist(_ info: [String: String], _ target: URL) throws {
   try PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0)
    .write(to: target.appendingPathComponent("Info.plist"))
  }
  let fields = ["CFBundleIdentifier":"org.fixture", "CFBundleShortVersionString":"2", "CFBundleVersion":"2"]
  let expected = ImportExpectation(bundleIdentifier:"org.fixture", shortVersion:"2", buildVersion:"2")
  let original = Download(), row = Imported("2"), retry = Redownload()
  original.origin = AppOrigin(source:"catalog",appID:"org.fixture",name:"Test",version:"2")
  original.expectation = expected
  original.expectation?.sha256 = String(repeating:"0",count:64)
  AppOrigins.shared.set(original.libraryOrigin, for:row.uuid!)
  retry.record(row, .installed)
  let record = try JSONDecoder().decode(InstallRecord.self, from:JSONEncoder().encode(retry.records[0]))
  for action in [{ retry.download(row) }, { retry.redownload(record) }] {
   DownloadManager.shared.latest = nil
   action()
   let verification = DownloadManager.shared.latest?.expectation
   precondition(verification == original.expectation, "Redownload dropped source verification")
   do { try ImportVerification.verifyBytes(ipa, expected:verification?.sha256); fatalError("Accepted mismatched redownload") }
   catch let notice as VerificationNotice { precondition(notice.rejected) }
  }
  for key in fields.keys {
   for bad: String? in ["wrong", nil] {
    var info = fields; info[key] = bad; try plist(info, app)
    do { _ = try ImportVerification.inspect(app, expecting:expected, deviceOS:"17"); fatalError("Accepted \(key)") }
    catch let notice as VerificationNotice {
     precondition(notice.rejected && notice.field == key && notice.expected == fields[key])
     precondition(![key, notice.expected, notice.actual].contains { notice.localizedDescription.contains($0) },
                  "Verification failure disclosed metadata outside the warning sheet")
    }
   }
  }
  try plist(["CFBundleIdentifier":"local.app"], app)
  let local = try ImportVerification.inspect(app, expecting:nil, deviceOS:"17")
  precondition(local == nil)
  try plist(fields.merging(["MinimumOSVersion":"18"]) { _,new in new }, app)
  let warning = try ImportVerification.inspect(app, expecting:expected, deviceOS:"17.5")
  precondition(warning?.rejected == false)
  let new = Imported("2"), old = Imported("1.9"), same = Imported("2.0"), active = Imported("1")
  let unknown = Imported("beta"), other = Imported("1"), signed = Signed("1"), signedNew = Signed("2")
  other.identifier = "other.app"
  new.date = .distantFuture; signedNew.date = .distantFuture
  for row: Row in [old,same,active,unknown,other,signed,signedNew,new] {
   let dir = s.getAppDirectory(for:row)!
   try fm.createDirectory(at:dir, withIntermediateDirectories:true)
   try plist(["CFBundleIdentifier":row.identifier!, "CFBundleShortVersionString":row.version!, "CFBundleExecutable":"binary"], dir)
   try Data("binary".utf8).write(to:dir.appendingPathComponent("binary"))
   if row !== new { s.rows.append(row) }
  }
  InstallQueue.shared.apps = [Queued(base:active)]
  func retire(_ row: Row, durable: Bool = true) {
   LibraryReplacement.retire(afterSaving:row, freshUUID:row.uuid!, replaceOlderEligible:durable)
  }
  let defaults = fixtureDefaults
  defer { defaults.removePersistentDomain(forName:suite) }
  let keys = [LibraryReplacement.olderKey,LibraryReplacement.sameKey,LibraryReplacement.signedKey]
  for key in keys { precondition(!defaults.bool(forKey:key)) }
  retire(new)
  defaults.set(true, forKey:keys[0])
  retire(new); precondition(s.rows.count == 7, "Deleted before fresh save")
  s.rows.append(new)
  defaults.removeObject(forKey:keys[0]); retire(new); precondition(s.rows.count == 8)
  defaults.set(true, forKey:keys[0])
  retire(new, durable:false); precondition(s.rows.count == 8)
  let binary = s.getAppDirectory(for:new)!.appendingPathComponent("binary")
  try fm.removeItem(at:binary); retire(new); precondition(s.rows.count == 8, "Missing durable payload")
  try Data().write(to:binary); retire(new); precondition(s.rows.count == 8, "Empty executable retired older copy")
  try Data("binary".utf8).write(to:binary)
  let download = Download(); download.action = .install
  let scratch = try await Import(old, download) {
   retire(new)
   precondition(s.rows.contains { $0 === old }, "Concurrent replacement deleted scratch during save")
   return old
  }.register(replaceOlderEligible:true)
  precondition(!LibraryReplacement.signingIsDurable(scratch))
  retire(new); precondition(s.rows.count == 8, "Scratch handoff lost protection")
  defaults.set(true, forKey:keys[1]); retire(new)
  precondition(s.rows.count == 7 && !s.rows.contains { $0 === same })
  retire(signedNew); precondition(s.rows.count == 7)
  defaults.set(true, forKey:keys[2])
  let modified = Sign(old, signedNew, .onlyModify)
  try await modified.addToDatabase()
  modified.commitDurableOutput(signedNew)
  precondition(s.rows.contains { $0 === signed }, "Modify-only retired a signed copy")
  let signing = Sign(old, signedNew, .default)
  try await signing.addToDatabase()
  precondition(s.rows.contains { $0 === signed }, "Registering a signed row retired the previous copy before signing committed")
  signing.commitDurableOutput(signedNew)
  precondition(s.rows.count == 6 && !s.rows.contains { $0 === signed }, "Durable signing did not retire older signed copy")
  print("PASS: staged digest, main bundle selection, authoritative metadata, compatibility and safe retirement")
 }
}
'''
    with tempfile.TemporaryDirectory() as tmp:
        work = Path(tmp)
        main = work / "check.swift"
        main.write_text(fixture)
        binary = work / "check"
        subprocess.run(["xcrun", "swiftc", "-parse-as-library",
                        ROOT / "RyukSign/Utilities/ImportVerification.swift", main, "-o", binary],
                       check=True, timeout=90)
        import os
        subprocess.run([binary, work], env={**os.environ, "CFFIXED_USER_HOME": tmp}, check=True, timeout=15)


if __name__ == "__main__":
    test_import_verification()
