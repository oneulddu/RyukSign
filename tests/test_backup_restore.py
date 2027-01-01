"""Exercise production backup manifest validation and restore with temporary files.

Storage, preferences and tweak services are isolated stubs; no app data is used.
"""
from pathlib import Path
import subprocess
import tempfile
import sys
from test_source_updates import STUBS, declaration, github_repository_parser, production, repository, ranking, update_dependencies

root = Path(__file__).resolve().parents[1]
source = (root / 'RyukSign/Backend/Observable/BackupManager.swift').read_text()
tweak_manager = (root / 'RyukSign/Backend/Observable/TweakManager.swift').read_text()
tweak_models = (root / 'RyukSign/Backend/Observable/TweakModels.swift').read_text()
checker = production("RyukSign/Backend/Observable/AppUpdateChecker.swift")
catalog = production("RyukSign/Backend/Storage/PublicCatalog.swift")
library_types = "\n".join(declaration(STUBS, s) for s in ("class NSManagedObject:", "protocol AppInfoPresentable", "class Row:", "final class Signed:", "final class Imported:", "final class Context:"))
program = r'''
import Foundation
import Combine
import CryptoKit
public struct Color: Codable, Hashable, Sendable {}
extension String {
    static func localized(_ value: String, arguments: CVarArg...) -> String { String(format:value,arguments:arguments) }
}
''' + (root / "RyukSign/Backend/Storage/SourceClassification.swift").read_text() + "\n" + github_repository_parser() + '\n' + (root / "RyukSign/Backend/GitHub/SourceURLPolicy.swift").read_text() + "\n" + declaration(
    (root / "RyukSign/Backend/Storage/AppOrigins.swift").read_text(), "struct AppOrigin:") + "\n" + declaration(production("RyukSign/Utilities/ImportVerification.swift"), "struct ImportExpectation:") + r'''
var library = URL(fileURLWithPath: "/unused")
struct AltSource { var sourceURL: URL?; var identifier: String?; var name: String?; var iconURL: URL?; var provenance:String? = "ordinary" }
enum RyukSignAPI { static func isPremiumSource(_ url: URL) -> Bool { url.host == "premium.example" } }
enum PremiumAuthority { static let hasOrigins = false }
enum ProvisioningProfile { enum Failure: Error { case duplicate } }
final class SourcesViewModel { static let shared = SourcesViewModel(); var anonymousEndpoints = Set<URL>() }
final class OptionsManager {
    struct Options { var alwaysRemove = [String]() }
    static let shared = OptionsManager()
    var options = Options()
    func saveOptions() {}
}
final class CertificatePair { var uuid: String?; var nickname:String?, password:String?, expiration:Date?; var ppQCheck=false; init(_ id: String) { uuid = id } }
final class Storage {
    static let selectedCertUUIDKey = "feather.selectedCertUUID", selectedCertIndexKey = "feather.selectedCert"
    static let selfUpdateCertUUIDKey = "Feather.selfUpdateCertUUID", selfUpdateCertIndexKey = "Feather.selfUpdateCertIndex"
    static let shared = Storage()
    let context = Context()
    var certificates: [CertificatePair] = []
    var selectedUUID: String?
    var selfUpdateUUID: String?
    var writes = 0
    var rows = [AltSource]()
    var restored = [AltSource]()
    func getSources() -> [AltSource] { rows }
    var unreadableClassification = false
    func withClassifiedSources<T>(_ body:([AltSource],Set<String>)->T) throws -> T {
        if unreadableClassification {throw CocoaError(.fileReadUnknown)}
        return body(rows,["https://premium.example:443","https://verified.example:443","https://xn--hst-hoa.example:443"])
    }
    var failSave = false
    func requireReady() throws {}
    func getAllCertificates() -> [CertificatePair] { certificates }
    enum Kind {case certificate, provision}
    func getFile(_ kind:Kind, from cert:CertificatePair)->URL? {
        let directory = FileManager.default.certificates(cert.uuid!)
        let items = try? FileManager.default.contentsOfDirectory(at:directory,includingPropertiesForKeys:nil)
        return items?.first { $0.pathExtension == (kind == .provision ? "mobileprovision" : "p12") }
    }
    func addProfile(_ url: URL, to cert:CertificatePair) throws {
        let folder = FileManager.default.certificates(cert.uuid!).appendingPathComponent("Profiles")
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
        try FileManager.default.copyItem(at:url,to:folder.appendingPathComponent(url.lastPathComponent))
    }
    func selectedCertificate()->CertificatePair? {getCertificate(byUUID:selectedUUID)}
    var selfUpdateCertificateUUID:String? { selfUpdateUUID }
    func getCertificate(byUUID uuid: String?) -> CertificatePair? {
        certificates.first { $0.uuid == uuid }
    }
    func setSelectedCertificate(uuid: String?) { selectedUUID = uuid }
    func setSelfUpdateCertificate(uuid: String?) { selfUpdateUUID = uuid }
    func addCertificate(uuid: String, password: String?, nickname: String?, ppq: Bool,
                        expiration: Date, completion: (Error?) -> Void) {
        if failSave { completion(CocoaError(.fileWriteUnknown)); return }
        writes += 1; certificates.insert(CertificatePair(uuid), at: 0); completion(nil)
    }
    func sourceExists(_ id: String) -> Bool { false }
    func addSource(_ url: URL, name: String?, identifier: String, iconURL: URL?, completion: (Error?) -> Void) {
        if failSave { completion(CocoaError(.fileWriteUnknown)); return }
        restored.append(AltSource(sourceURL:url,identifier:identifier,name:name,iconURL:iconURL))
        writes += 1; completion(nil)
    }
}
final class UserDefaults {
    static let standard = UserDefaults()
    var writes = 0
    var saved = [String:Any]()
    var registered = [String:Any]()
    func dictionaryRepresentation()->[String:Any] {registered.merging(saved) { _, saved in saved }}
    func persistentDomain(forName name:String)->[String:Any]? {saved}
    func object(forKey key:String)->Any? {saved[key]}
    func dictionary(forKey key:String)->[String:Any]? {saved[key] as? [String:Any]}
    func string(forKey key:String)->String? {saved[key] as? String}
    func bool(forKey key:String)->Bool {saved[key] as? Bool ?? false}
    func data(forKey key:String)->Data? {saved[key] as? Data}
    func stringArray(forKey key:String)->[String]? {saved[key] as? [String]}
    func set(_ value: Any?, forKey: String) { writes += 1; saved[forKey] = value }
    func removeObject(forKey key:String) { saved.removeValue(forKey:key) }
}
struct TweakFolder: Codable { let id:UUID; let name:String }
struct TweakComponent: Codable { let fileName:String; let fileSize:Int64 }
struct TweakVersion: Codable { let id:UUID; let components:[TweakComponent]
''' + declaration(tweak_models, "var componentSize:") + '\n' + declaration(tweak_models, "var fileSize: Int64 {") + r'''
}
struct ManagedTweak: Codable { let id:UUID; let name:String; let versions:[TweakVersion]; let folderId:UUID? }
enum TweakFileType {case dylib, other; init(fileExtension:String) {self = fileExtension == "dylib" ? .dylib : .other}}
final class TweakManager {
    static let shared = TweakManager()
    var tweaks = [ManagedTweak](), folders = [TweakFolder]()
    let _fm = FileManager.default
    var folderManifestPath = "folders.json"
    var _foldersURL: URL { _fm.tweaksLibrary(folderManifestPath) }
''' + '\n'.join(declaration(tweak_manager, s) for s in ("var _manifestURL:", "func persist<", "func persistTweaks(", "func persistFolders(", "func mergeFromBackup(")) + r'''
}
extension FileManager {
    func uniqueTemporaryDirectory(_ name:String)->URL {library.appendingPathComponent(name+UUID().uuidString)}
    var tweaksLibrary:URL {library.appendingPathComponent("Tweaks")}
    func tweaksLibrary(_ id:String)->URL { tweaksLibrary.appendingPathComponent(id) }
    func certificates(_ uuid: String) -> URL { library.appendingPathComponent("Certificates").appendingPathComponent(uuid) }
    func removeFileIfNeeded(at url: URL) throws {
        if fileExists(atPath: url.path) { try removeItem(at: url) }
    }
}
extension Bundle { var version:String {"fixture"} }
enum ZipWriter {
    static var onPack: (() throws -> Void)?
    static var corrupt = false
    static func write(_ paths:[URL],to zipFilePath:URL) throws {
        try onPack?()
        var contents=[String:Data]()
        let fm = FileManager.default
        for case let file as URL in fm.enumerator(at:paths[0],includingPropertiesForKeys:[.isRegularFileKey])! {
            if try file.resourceValues(forKeys:[.isRegularFileKey]).isRegularFile == true {
                contents[String(file.path.dropFirst(paths[0].path.count + 1))] = try Data(contentsOf:file)
            }
        }
        if corrupt { contents.removeValue(forKey:"manifest.json") }
        try PropertyListEncoder().encode(contents).write(to:zipFilePath)
    }
}
enum Policy {case userImport}
enum ArchiveExtraction {
    static func unzip(_ zip:URL,to dir:URL,policy:Policy,checkpoint:() throws -> Void) throws {
        for (name, bytes) in try PropertyListDecoder().decode([String:Data].self,from:Data(contentsOf:zip)) {
            try checkpoint()
            let file = dir.appendingPathComponent(name)
            try FileManager.default.createDirectory(at:file.deletingLastPathComponent(),withIntermediateDirectories:true)
            try bytes.write(to:file)
        }
    }
}
''' + source + "\n" + production("RyukSign/Utilities/Handlers/BackupCrypto.swift", ("NimbleExtensions",)) + "\n" + production("RyukSign/Backend/Observable/SkippedUpdatesManager.swift") + "\n" + library_types + "\n" + repository() + "\n" + declaration(checker, "struct AppUpdate:") + '''
struct PublicAcquisition:Codable { static func persisted(_ id:String?) throws -> Self? { nil } }
''' + declaration(production("RyukSign/Backend/Storage/AppOrigins.swift"), "final class AppOrigins:").replace("URL.applicationSupportDirectory", "library") + "\nenum PublicProjection {\n" + "\n".join(
    declaration(catalog, s) for s in ("static func digest(_ parts: String...", "static func digest(_ parts: [String]", "static func fingerprint", "struct Library {")
) + "\n}\n" + '''
@MainActor final class AppUpdateChecker {
 static let shared = AppUpdateChecker()
 var pins:[String:AppOrigin] = [:], updates = [1], libraryKeys = Set<String>(), _task:Task<Void,Never>?
 var _byLibraryUUID = [String:Int](), _githubByUUID = [String:Int](), _githubKeys = [String:String]()
 let _trigger = PassthroughSubject<Void,Never>()
''' + declaration(checker,"static func persistedPins(") + "\n" + declaration(checker,"func reloadPreferences(") + "\n" + ranking(checker) + "\n" + declaration((root / 'RyukSign/Backend/GitHub/PremiumOrigin.swift').read_text(),'struct PremiumOrigin:') + '\n' + declaration((root / 'RyukSign/Backend/GitHub/PremiumOrigin.swift').read_text(),'enum SourceProvenance:') + '\n' + update_dependencies() + '\n' + r'''
@main struct Check {
    static func main() async throws {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        library = root.appendingPathComponent("library")
        try fm.createDirectory(at: library.appendingPathComponent("Certificates"), withIntermediateDirectories: true)
        let sentinel = library.appendingPathComponent("sentinel")
        try Data("untouched".utf8).write(to: sentinel)
        let valid = "A1234567-1234-1234-1234-123456789ABC"
        func manifest(_ ids: [String]) -> BackupManifest {
            BackupManifest(version: 2, createdAt: Date(), appVersion: "3.0.1",
                contents: [.certificates, .sources, .settings, .tweaks],
                certificates: ids.map { .init(uuid: $0, expiration: Date(), ppq: false) },
                sources: [.init(identifier: "test", url: URL(string: "https://example.invalid")!)])
        }
        func fixture(_ manifest:BackupManifest, files:[String:Data] = [:]) throws -> URL {
            let url = root.appendingPathComponent(UUID().uuidString + ".ryukbackup")
            var contents = files
            contents["manifest.json"] = try JSONEncoder().encode(manifest)
            try BackupCrypto.seal(PropertyListEncoder().encode(contents),password:"").write(to:url)
            return url
        }
        func payload(_ file:URL) throws -> [String:Data] {
            try PropertyListDecoder().decode([String:Data].self,from:BackupCrypto.unseal(Data(contentsOf:file),password:"test"))
        }
        func archive(_ ids: [String]) async throws -> BackupArchive {
            try await BackupManager.shared.open(fixture(manifest(ids),files:["certs/"+valid+"/certificate.p12":Data("new".utf8)]), password:"")
        }
        // Invalid ID last: even a preceding valid certificate must not be restored.
        for invalid in ["", ".", "..", "../sentinel", "/tmp", "a/b", "a\\b", valid + "/..", valid + "\0", "not-a-uuid"] {
            var rejected = false
            do { _ = try await archive([valid, invalid]) }
            catch { rejected = true }
            assert(rejected)
            assert(Storage.shared.writes == 0 && UserDefaults.standard.writes == 0 && !fm.fileExists(atPath:fm.tweaksLibrary.path))
            assert(!fm.fileExists(atPath: fm.certificates(valid).path))
            assert(try! Data(contentsOf: sentinel) == Data("untouched".utf8))
        }
        func checkLegacyCredentials() async throws {
            let safe = URL(string:"https://safe.example/catalog")!, dirty = URL(string:"https://safe.example/catalog?%54oKeN=sentinel-PAT")!
            let login = URL(string:"https://u:sentinel-PAT@host.example/file")!
            let fragment = URL(string:"https://example.com/apps.json#access_token=sentinel-PAT")!
            Storage.shared.rows = [.init(sourceURL:fragment,identifier:"fragment"),.init(sourceURL:dirty,identifier:"bad"),.init(sourceURL:safe,identifier:login.absoluteString),
                               .init(sourceURL:safe,identifier:"clean",iconURL:dirty),.init(sourceURL:URL(string:"https://premium.example/private"),identifier:"premium")]
            let exported = BackupManager.exportableSources()
            Storage.shared.unreadableClassification = true
            assert(BackupManager.exportableSources().isEmpty)
            Storage.shared.unreadableClassification = false
            var outgoing = manifest([])
            assert(exported.map(\.url.absoluteString).joined(separator:"\n") == safe.absoluteString)
            let cleanPin = AppOrigin(source:"clean",appID:"app",name:nil,version:nil)
            let leakedPin = AppOrigin(source:dirty.absoluteString,appID:"app",name:nil,version:nil)
            let settings: [String:Any] = ["RyukSign.updatePins":try JSONEncoder().encode(["safe":cleanPin,"bad":leakedPin,login.absoluteString:cleanPin]),
                                      "RyukSign.excludedSourceIdentifiers":["clean",login.absoluteString,fragment.absoluteString],
                                      "RyukSign.githubRepositories":["owner/app"],"RyukSign.gitHubTokens":"sentinel-PAT",
                                      "RyukSign.gitHubTokenSources":["github.com/owner/app":"fixture"],
                                      "RyukSign.vault.gitHubTokens":"sentinel-PAT"]
            func checkSettings(_ values:[String:Any], restoring:Bool = false) throws {
            let plist = try PropertyListSerialization.data(fromPropertyList:values,format:.xml,options:0)
            let dict = try PropertyListSerialization.propertyList(from:plist,format:nil) as! [String:Any]
            let pins = try JSONDecoder().decode([String:AppOrigin].self,from:dict["RyukSign.updatePins"] as! Data)
            assert(pins == ["safe":cleanPin] && dict["RyukSign.excludedSourceIdentifiers"] as? [String] == ["clean"])
            assert(dict["RyukSign.githubRepositories"] as? [String] == (restoring ? ["owner/app"] : []),
                   "standalone GitHub repositories may be restored but need anonymous evidence to export")
            assert(dict["RyukSign.gitHubTokenSources"] == nil && !String(decoding:plist,as:UTF8.self).contains("sentinel-PAT"))
            }
            UserDefaults.standard.saved = settings
            let manager = BackupManager()
            assert(manager.availableComponents().counts[.sources] == 1)
            let backup = try await manager.makeBackup(password:"test",components:[.sources,.settings])
            let files = try payload(backup)
            let manifestBytes = files["manifest.json"]!
            let decodedRows = try JSONDecoder().decode(BackupManifest.self,from:manifestBytes).sources
            assert(decodedRows.count == 1 && decodedRows[0].identifier == "clean" && decodedRows[0].iconURL == nil)
            assert(!String(decoding:manifestBytes,as:UTF8.self).contains("sentinel-PAT"))
            try checkSettings(PropertyListSerialization.propertyList(from:files["settings.plist"]!,format:nil) as! [String:Any])
            UserDefaults.standard.saved = [:]
            outgoing.sources = [.init(identifier:"fragment",url:fragment),.init(identifier:"dirty",url:login),.init(identifier:dirty.absoluteString,url:safe),.init(identifier:"clean",url:safe,iconURL:fragment)]
            let mixed = try await manager.open(fixture(outgoing,files:["settings.plist":
                PropertyListSerialization.data(fromPropertyList:settings,format:.binary,options:0)]),password:"")
            let summary = try manager.restore(mixed,components:[.sources,.settings])
            assert(summary.lines.contains("Sources: 1 added, 3 skipped"))
            assert(Storage.shared.restored.count == 1 && Storage.shared.restored[0].identifier == "clean" && Storage.shared.restored[0].iconURL == nil)
            try checkSettings(UserDefaults.standard.saved,restoring:true)
        }
        for duplicate in [valid, valid.lowercased()] {
            var rejected = false
            do { _ = try await archive([valid, duplicate]) } catch { rejected = true }
            assert(rejected && Storage.shared.writes == 0)
        }
        // Legacy manifest inference and lower-case UUID spelling remain accepted.
        var legacy = manifest([valid.lowercased()])
        legacy.version = 1; legacy.contents = nil
        let decoded = try JSONDecoder().decode(BackupManifest.self, from: JSONEncoder().encode(legacy))
        try decoded.validateCertificateIdentifiers()
        assert(decoded.storedContents.contains(.certificates))
        assert(decoded.certificates[0].uuid == valid.lowercased())
        try manifest([]).validateCertificateIdentifiers()

        let failureInput = try await archive([valid])
        Storage.shared.failSave = true
        do { _ = try BackupManager().restore(failureInput, components: [.certificates]); fatalError("Save failure ignored") } catch {}
        assert(Storage.shared.writes == 0 && !fm.fileExists(atPath: fm.certificates(valid).path))
        do { _ = try BackupManager().restore(failureInput, components: [.sources]); fatalError("Source failure ignored") } catch {}
        assert(Storage.shared.writes == 0)
        Storage.shared.failSave = false
        let orphan = fm.certificates(valid)
        try fm.createDirectory(at: orphan, withIntermediateDirectories: true)
        let orphanFile = orphan.appendingPathComponent("recover.p12")
        try Data("recover".utf8).write(to: orphanFile)
        _ = try BackupManager().restore(failureInput, components: [.certificates])
        assert(Storage.shared.writes == 0 && (try! Data(contentsOf: orphanFile)) == Data("recover".utf8))
        try fm.removeItem(at: orphan)
        try fm.createSymbolicLink(at: orphan, withDestinationURL: root.appendingPathComponent("missing-target"))
        _ = try BackupManager().restore(failureInput, components: [.certificates])
        assert(Storage.shared.writes == 0 && (try? fm.destinationOfSymbolicLink(atPath: orphan.path)) != nil)
        try fm.removeItem(at: orphan)
        let input = try await archive([valid])
        _ = try BackupManager().restore(input, components: [.certificates])
        assert(Storage.shared.writes == 1)
        let restored = fm.certificates(valid).appendingPathComponent("certificate.p12")
        assert(try! Data(contentsOf: restored) == Data("new".utf8))
        try Data("existing".utf8).write(to: restored)
        _ = try BackupManager().restore(input, components: [.certificates])
        assert(Storage.shared.writes == 1)
        assert(try! Data(contentsOf: restored) == Data("existing".utf8))
        let lowerCase = try await archive([valid.lowercased()])
        _ = try BackupManager().restore(lowerCase, components: [.certificates])
        assert(Storage.shared.writes == 1)
        assert(try! Data(contentsOf: restored) == Data("existing".utf8))
        print("PASS: invalid/duplicate IDs reject before writes; valid restore, legacy IDs and existing certificates preserved")
        try await checkLegacyCredentials()
        let verifiedID = "https://identity.example/favorite"
        let legacyCatalog = URL(string:"https://feed.example/repo.json?lang=en&v=2")!
        let variant = URL(string:"HTTPS://FEED.EXAMPLE:443/repo.json?v=2&lang=%65n#display")!
        let encodedHostIcon = URL(string:"https://F%45ED.example:443/repo.json?lang=en&v=2")!
        let ordinary = AltSource(sourceURL:URL(string:"https://public.example/feed"),identifier:"ordinary",iconURL:encodedHostIcon)
        let verified = AltSource(sourceURL:URL(string:"https://verified.example/feed"),identifier:verifiedID,provenance:"verifiedCatalog")
        let different = URL(string:"https://feed.example/repo.json?lang=fr&v=2")!
        let unknownID = "https://private-id.example/legacy"
        let brokenHost = "https://[broken]/icon"
        assert(SourceURLPolicy.webURL(brokenHost) == nil && SourceURLPolicy.exportable(URL(string:brokenHost),identifier:nil) == nil,
               "bracketed non-IPv6 host was exportable")
        let malformed = ["http://exa%20mple/","https://ex%2Fample/","x://a%3Ab/",brokenHost,"https://[::1%2525]/"]
        for text in malformed {
            let url = URL(string:text)!
            assert(!SourceURLPolicy.endpointKey(url).isEmpty && SourceURLPolicy.webURL(text) == nil,"malformed host admitted: " + text)
        }
        Storage.shared.rows = [ordinary, verified, AltSource(sourceURL:legacyCatalog,identifier:"legacy",provenance:nil),
             AltSource(sourceURL:URL(string:"http://public.example/old"),identifier:unknownID,provenance:nil),
             AltSource(sourceURL:URL(string:"https://github.com/Acme/Private"),identifier:"Acme/RestrictedID",
                       iconURL:URL(string:"https://github.com/Acme/PrivateIcon"),provenance:nil),
             AltSource(sourceURL:URL(string:"https://public.example/other"),identifier:variant.absoluteString),
             AltSource(sourceURL:variant,identifier:"legacy-alias"), AltSource(sourceURL:different,identifier:"different")]
        Storage.shared.rows += malformed.map { AltSource(sourceURL:URL(string:$0),identifier:"invalid "+$0) }
        Storage.shared.rows.append(AltSource(sourceURL:URL(string:"HTTPS://H%C3%BCst.example/other.json"),identifier:"encoded-idn"))
        Storage.shared.rows += [
            AltSource(sourceURL:URL(string:"https://github.com/Owner/Repo?nightlies=1"),identifier:"github.com/owner/repo"),
            AltSource(sourceURL:URL(string:"https://[2001:db8::a]/repo.json"),identifier:"legacy-ipv6",provenance:nil),
            AltSource(sourceURL:URL(string:"https://public.example/v6"),identifier:"v6-icon",
                      iconURL:URL(string:"https://[2001:0db8:0:0:0:0:0:000a]/repo.json"))]
        let visible = BackupManager.exportableSources()
        assert(!visible.contains { $0.identifier == "encoded-idn" },"encoded IDN escaped the ASCII deny-set")
        assert(visible.first { $0.identifier == "ordinary" }?.iconURL == nil,"encoded-host alias escaped as a backup icon")
        assert(Set(visible.map(\.identifier)) == ["ordinary","different","v6-icon"] && visible.allSatisfy {$0.iconURL == nil},
               "canonical legacy endpoint escaped via manifest")
        let publicEndpoint = URL(string:"https://github.com/Public-Org/App")!
        Storage.shared.rows.append(AltSource(sourceURL:publicEndpoint,identifier:"github.com/public-org/app"))
        let verifiedLab = URL(string:"https://gitlab.com/team/public/-/raw/main/apps.json")!
        let privateLab = URL(string:"https://gitlab.com/team/private/-/raw/main/apps.json")!
        Storage.shared.rows.append(AltSource(sourceURL:verifiedLab,identifier:"public-lab"))
        Storage.shared.rows.append(AltSource(sourceURL:privateLab,identifier:"private-lab"))
        SourcesViewModel.shared.anonymousEndpoints = [publicEndpoint,verifiedLab]
        UserDefaults.standard.saved = [:]
        SourceCollections.shared.toggleFavorite(verified)
        SourceCollections.shared.toggleFavorite(ordinary)
        let protected = [verifiedID,"legacy","legacy-alias",variant.absoluteString,unknownID,"https://premium.example/other"] + malformed
        let clean = AppOrigin(source:"ordinary",appID:"app",name:nil,version:nil)
        var pins = ["safe":clean,variant.absoluteString:clean]
        let nightly = "github.com/owner/repo/actions", privateApp = "github.com/owner/repo/example"
        let skippedKey = SkippedUpdatesManager.defaultsKey
        let safeIDs = ["safe","com.example.app","github.com/public-org/app/example",verifiedLab.absoluteString]
        let skipped = safeIDs + [nightly,privateApp,"https://api.github.com/repos/owner/repo/releases",privateLab.absoluteString]
        for restoring in [false,true] {
            let malformedIDs: [Any] = ["com.example.app",42]
            assert(BackupManager.safeSettings([skippedKey:malformedIDs],restoring:restoring)[skippedKey] == nil,
                   "non-string skipped IDs must fail closed")
        }
        let visibleFilter = SourceFilter(keywords:["Example"])
        let filters = [visibleFilter, SourceFilter(keywords:[privateApp]), SourceFilter(keywords:["Team"],sources:[nightly])]
        pins["other"] = AppOrigin(source:"ordinary",appID:privateApp,name:nil,version:nil)
        pins["unattributed"] = AppOrigin(source:nil,appID:"app",name:nil,version:nil)
        for (i,id) in protected.enumerated() {pins["blocked-\(i)"] = AppOrigin(source:id,appID:"app",name:nil,version:nil)}
        let preferences: [String:Any] = [
            skippedKey:skipped,
            "RyukSign.notifyFutureFlag":true,"RyukSign.notifyAppUpdates":true,"RyukSign.notifySourceNews":true,"RyukSign.onboarding.state":"complete",
            "RyukSign.favoriteSources":UserDefaults.standard.stringArray(forKey:"RyukSign.favoriteSources")! + Array(protected.dropFirst()),
            "RyukSign.excludedSourceIdentifiers":["ordinary"] + protected,
            "RyukSign.githubRepositories":["acme/private","public-org/app","acme/restrictedid","acme/privateicon","OWNER/repo"] + protected,
            "RyukSign.hiddenApps":["com.example.safe","github.com/public-org/app/example",nightly,privateApp,"ordinary|" + privateApp,"GitHub.com/acme/private/actions/mod"],
            "RyukSign.sourceFilters":try JSONEncoder().encode(filters),
            "RyukSign.updatePins":try JSONEncoder().encode(pins), "RyukSign.appearance":"light"]
        func checkPreferences(_ settings:[String:Any]) throws {
            assert(settings[skippedKey] as? [String] == safeIDs,"private or orphaned provider ID escaped skipped updates")
            assert(["RyukSign.notifyAppUpdates","RyukSign.notifySourceNews","RyukSign.onboarding.state"].allSatisfy { settings[$0] == nil })
            if settings["RyukSign.notifyFutureFlag"] != nil { print("FAIL: future notification consent escaped"); exit(1) }
            assert(settings["RyukSign.favoriteSources"] as? [String] == ["ordinary"],"protected favorite escaped settings")
            assert(settings["RyukSign.excludedSourceIdentifiers"] as? [String] == ["ordinary"])
            assert(settings["RyukSign.githubRepositories"] as? [String] == ["public-org/app"],"mixed-case protected GitHub repository escaped settings")
            assert(settings["RyukSign.hiddenApps"] as? [String] == ["com.example.safe","github.com/public-org/app/example"],
                   "hidden GitHub app lacks matching anonymous source evidence")
            let restoredFilters = try JSONDecoder().decode([SourceFilter].self,from:settings["RyukSign.sourceFilters"] as! Data)
            assert(restoredFilters == [visibleFilter],"private GitHub identifier escaped filter settings")
            let saved = try JSONDecoder().decode([String:AppOrigin].self,from:settings["RyukSign.updatePins"] as! Data)
            assert(saved == ["safe":clean])
        }
        UserDefaults.standard.saved = preferences
        let manager = BackupManager()
        let local = library.appendingPathComponent("LocalPublication")
        try fm.createDirectory(at:local.appendingPathComponent("Acquisitions"),withIntermediateDirectories:true)
        let witnesses = ["ledger.json","Acquisitions/" + valid]
        for path in witnesses { try Data("private-state".utf8).write(to:local.appendingPathComponent(path)) }
        let settingsBackup = try await manager.makeBackup(password:"test",components:[.settings])
        let packed = try payload(settingsBackup)
        assert(Set(packed.keys) == ["manifest.json","settings.plist"],"installation-local files reached the archive")
        try checkPreferences(PropertyListSerialization.propertyList(from:packed["settings.plist"]!,format:nil) as! [String:Any])
        var injected = Dictionary(uniqueKeysWithValues:witnesses.map { ("LocalPublication/"+$0,Data("restored-state".utf8)) })
        injected["settings.plist"] = try PropertyListSerialization.data(fromPropertyList:preferences,format:.binary,options:0)
        let inputSettings = try await manager.open(fixture(manifest([]),files:injected),password:"")
        UserDefaults.standard.saved = [:]
        let warm = AppUpdateChecker.shared, ignores = SkippedUpdatesManager.shared
        Storage.shared.context.imported = [Imported(valid,"safe","1")]
        let listing = try JSONDecoder().decode(ASRepository.self,from:Data(#"{"name":"Ordinary","apps":[{"name":"Example","bundleIdentifier":"safe","version":"2","downloadURL":"https://public.example/file","iconURL":"https://public.example/icon"}]}"#.utf8))
        func updateEvidence() throws -> (stamp:String?,ids:[String]) {
            let snapshot = try PublicProjection.Library()
            let copies = snapshot.copies.compactMap { AppUpdateChecker.LibraryEntry($0,origins:snapshot.origins) }
            let result = AppUpdateChecker._compute(.init(sources:[.init(id:"ordinary",name:"Ordinary",repository:listing)],library:copies,ignored:snapshot.ignored,pins:snapshot.pins))
            return (snapshot.stamp,result.updates.map(\.id))
        }
        let before = try updateEvidence()
        assert(before.stamp != nil && before.ids == ["safe"])
        _ = try manager.restore(inputSettings,components:[.settings])
        if warm.pins != ["safe":clean] || !warm.updates.isEmpty || !ignores.isIgnored("safe") { print("FAIL: warm preferences did not reload"); exit(1) }
        let after = try updateEvidence()
        assert(after.stamp != nil && before.stamp != after.stamp && after.ids.isEmpty,"restored ignores must immediately change library evidence and mute the update")
        for path in witnesses { let bytes = try Data(contentsOf:local.appendingPathComponent(path)); assert(bytes == Data("private-state".utf8)) }
        try checkPreferences(UserDefaults.standard.saved)
        Storage.shared.rows.removeAll { $0.identifier == "github.com/owner/repo" || $0.sourceURL == privateLab }
        UserDefaults.standard.saved = preferences
        let orphaned = try await manager.makeBackup(password:"test",components:[.settings])
        let orphanedFiles = try payload(orphaned)
        try checkPreferences(PropertyListSerialization.propertyList(from:orphanedFiles["settings.plist"]!,format:nil) as! [String:Any])
        Storage.shared.rows.removeAll { $0.provenance == "verifiedCatalog" }
        UserDefaults.standard.saved = preferences
        let afterReset = try await manager.makeBackup(password:"test",components:[.settings])
        let resetFiles = try payload(afterReset)
        let resetSettings = try PropertyListSerialization.propertyList(from:resetFiles["settings.plist"]!,format:nil) as! [String:Any]
        assert(resetSettings["RyukSign.favoriteSources"] as? [String] == ["ordinary"],"post-reset favorite escaped settings-only backup")
        try checkPreferences(resetSettings)
        var malformedManifest = manifest([])
        malformedManifest.sources = malformed.enumerated().flatMap { i, text -> [BackupManifest.Source] in
            let bad = URL(string:text)!
            return [.init(identifier:"bad\(i)",url:bad),.init(identifier:text,url:different),
                    .init(identifier:"ok\(i)",url:different,iconURL:bad)]
        }
        Storage.shared.restored = []
        let malformedInspection = try await manager.open(fixture(malformedManifest),password:"")
        _ = try manager.restore(malformedInspection,components:[.sources])
        assert(Storage.shared.restored.compactMap(\.identifier) == ["ok0","ok1","ok2","ok3","ok4"] &&
               Storage.shared.restored.allSatisfy {$0.iconURL == nil},"malformed manifest host reached storage")
        Storage.shared.unreadableClassification = true
        assert(BackupManager.safeSettings(preferences) as? [String:String] == ["RyukSign.appearance":"light"])
        assert(BackupManager.safeSettings(preferences,restoring:true)[skippedKey] == nil,"restored skips require classification")
        Storage.shared.unreadableClassification = false
        Storage.shared.rows = []
        Storage.shared.restored = []
        let other = "B1234567-1234-1234-1234-123456789ABC"
        var native = manifest([valid.lowercased(), other])
        native.selectedCertUUID = valid.lowercased()
        native.selfUpdateCertUUID = other
        native.sources.append(.init(identifier:"second",url:URL(string:"https://second.example")!))
        let explicit = "RyukSign.appearance", registered = "RyukSign.cacheSources", unselected = "Feather.userTintColor"
        UserDefaults.standard.registered = [registered:true, explicit:"dark"]
        UserDefaults.standard.saved = [explicit:"dark",unselected:"#123456","Feather.webManager.pass":"private",
                                      "RyukSign.PublicationConsent":"private","RyukSign.unknown":"private"]
        Storage.shared.certificates[0].password = "private"
        let portable = try await manager.makeBackup(password:"test",components:[.certificates,.settings])
        let portableFiles = try payload(portable)
        let saved = try PropertyListSerialization.propertyList(from:portableFiles["settings.plist"]!,format:nil) as! [String:String]
        assert(saved == [explicit:"dark",unselected:"#123456"] && Set(portableFiles.keys) == ["settings.plist","manifest.json"])
        let metadata = try JSONDecoder().decode(BackupManifest.self,from:portableFiles["manifest.json"]!)
        assert(metadata.certificates.count == 1 && metadata.certificates[0].password == nil && metadata.selectedCertUUID == nil)
        let owner = fm.certificates(valid)
        let profile = owner.appendingPathComponent("Profiles/\(UUID()).mobileprovision")
        try fm.createDirectory(at:profile.deletingLastPathComponent(),withIntermediateDirectories:true)
        try fm.createSymbolicLink(at:profile,withDestinationURL:sentinel)
        do { _ = try await manager.makeBackup(password:"test",components:[.certificates]); fatalError("linked profile admitted") }
        catch BackupManager.Failure.unsafeFile {}
        try fm.removeItem(at:profile)
        try Data("extension".utf8).write(to:profile)
        let withProfile = try await manager.makeBackup(password:"test",components:[.certificates])
        let profileFiles = try payload(withProfile)
        assert(Set(profileFiles.keys) == ["manifest.json","certs/\(valid)/Profiles/\(profile.lastPathComponent)"])
        try fm.removeItem(at:profile)
        let profilePreview = try await manager.open(withProfile,password:"test")
        let selectedProfiles = Set(profilePreview.items.map(\.id))
        let linkedPrimary = owner.appendingPathComponent("linked.mobileprovision")
        try fm.createSymbolicLink(at:linkedPrimary,withDestinationURL:sentinel)
        do { _ = try await manager.restore(profilePreview,selected:selectedProfiles); fatalError("linked primary admitted") }
        catch BackupManager.Failure.unsafeFile {}
        try fm.removeItem(at:linkedPrimary)
        for name in ["certificate.mobileprovision","cert.mobileprovision","My Distribution Profile.mobileprovision"] {
            let main = owner.appendingPathComponent(name)
            try Data("main".utf8).write(to:main)
            _ = try await manager.restore(profilePreview,selected:selectedProfiles)
            assert(try! Data(contentsOf:profile) == Data("extension".utf8))
            try fm.removeItem(at:main)
            try fm.removeItem(at:profile)
        }

        let firstTweak = UUID(), secondTweak = UUID(), version = UUID()
        let tweakFolder = TweakFolder(id:UUID(),name:"Utilities")
        func tweak(_ id:UUID, sizes:[Int64] = [3]) -> ManagedTweak {
            let components = sizes.enumerated().map { TweakComponent(fileName:$0.offset == 0 ? "test.dylib" : "extra.dylib",fileSize:$0.element) }
            return .init(id:id,name:id.uuidString,versions:[.init(id:version,components:components)],folderId:tweakFolder.id)
        }
        for (sizes, bounded) in [([Int64.min, 3], Int64(3)), ([Int64.max, 1], Int64.max)] {
            let invalid = tweak(firstTweak,sizes:sizes)
            assert(invalid.versions[0].fileSize == bounded, "Invalid persisted sizes must be clamped")
            let malformed = try fixture(native,files:["tweaks/library.json":JSONEncoder().encode([invalid])])
            do { _ = try await manager.open(malformed,password:""); fatalError("Invalid component sizes admitted") }
            catch BackupManager.Failure.unsafeFile {}
        }
        let files = ["settings.plist":portableFiles["settings.plist"]!,
            "tweaks/folders.json":try JSONEncoder().encode([tweakFolder]),
            "tweaks/library.json":try JSONEncoder().encode([tweak(firstTweak),tweak(secondTweak)]),
            "tweaks/\(firstTweak)/\(version)/test.dylib":Data("one".utf8),
            "tweaks/\(secondTweak)/\(version)/test.dylib":Data("two".utf8)]
        let picked = try fixture(native,files:files)
        let staged = try StagedBackup(copying:picked)
        let independent = try StagedBackup(copying:picked)
        try fm.removeItem(at:picked)
        let preview = try await manager.open(staged,password:"")
        let sibling = try await manager.open(independent,password:"")
        func verifyTransactionalRestore() async throws {
            let selected = Set(preview.items.filter { $0.id.key.component == .tweaks }.map(\.id))
            let store = TweakManager.shared
            let first = fm.tweaksLibrary(firstTweak.uuidString), second = fm.tweaksLibrary(secondTweak.uuidString)
            let folderFile = fm.tweaksLibrary("folders.json"), tweakFile = fm.tweaksLibrary("library.json")
            try fm.createDirectory(at:second,withIntermediateDirectories:true)
            let orphanFile = second.appendingPathComponent("keep")
            try Data("unrelated".utf8).write(to:orphanFile)
            do { _ = try await manager.restore(preview,selected:selected); fatalError("Partial collision reported success") }
            catch let error as CocoaError where error.code == .fileWriteFileExists {}
            assert(try! Data(contentsOf:orphanFile) == Data("unrelated".utf8))
            assert(!fm.fileExists(atPath:first.path) && store.tweaks.isEmpty && store.folders.isEmpty)
            assert(!fm.fileExists(atPath:folderFile.path) && !fm.fileExists(atPath:tweakFile.path))
            try fm.removeItem(at:second)

            let missingTarget = "missing-folders-target"
            try fm.createSymbolicLink(atPath:folderFile.path,withDestinationPath:missingTarget)
            do { _ = try await manager.restore(preview,selected:selected); fatalError("Dangling folders manifest accepted") }
            catch let error as CocoaError where error.code == .fileReadCorruptFile {}
            assert(try! fm.destinationOfSymbolicLink(atPath:folderFile.path) == missingTarget)
            try fm.removeItem(at:folderFile)

            let originalFolders = Data("[ ]\n".utf8)
            try originalFolders.write(to:folderFile)
            let originalLink = folderFile.deletingLastPathComponent().appendingPathComponent("original-folders")
            try fm.linkItem(at:folderFile,to:originalLink)
            for failFolderWrite in [true,false] {
                if failFolderWrite { store.folderManifestPath = "missing/folders.json" }
                else { try fm.createDirectory(at:tweakFile,withIntermediateDirectories:false) }
                do { _ = try await manager.restore(preview,selected:selected); fatalError("Manifest write failure reported success") }
                catch let error as CocoaError where failFolderWrite && error.code == .fileNoSuchFile {}
                catch let error as CocoaError where !failFolderWrite && error.code == .fileReadCorruptFile {}
                assert(store.tweaks.isEmpty && store.folders.isEmpty)
                assert(!fm.fileExists(atPath:first.path) && !fm.fileExists(atPath:second.path), "Manifest failure left orphan tweaks")
                assert(try! Data(contentsOf:folderFile) == originalFolders)
                assert(try! fm.attributesOfItem(atPath:folderFile.path)[.systemFileNumber] as? NSNumber ==
                       fm.attributesOfItem(atPath:originalLink.path)[.systemFileNumber] as? NSNumber,
                       "Rollback allocated a replacement instead of restoring the original folders file")
                if failFolderWrite { store.folderManifestPath = "folders.json" }
                else { try fm.removeItem(at:tweakFile) }
            }
        }
        try await verifyTransactionalRestore()
        let wanted: Set<BackupItemID.Key> = [.certificate(UUID(uuidString:valid)!),.source(1),.setting(explicit),.tweak(firstTweak)]
        let ids = Set(preview.items.filter {wanted.contains($0.id.key)}.map(\.id))
        assert(ids.count == 4)
        UserDefaults.standard.saved = [explicit:"light",registered:false,unselected:"#ffffff"]
        Storage.shared.selectedUUID = other; Storage.shared.selfUpdateUUID = "keep"
        Storage.shared.certificates.append(CertificatePair(other))
        let pub = NotificationCenter.default.publisher(for:.init("RyukSign.localPublicationReset"))
        var resets = 0
        let observer = pub.sink { _ in resets += 1 }
        defer {observer.cancel()}
        for bad in [sibling.items[0].id, .init(inspection:preview.id,key:.source(1234))] {
            do { _ = try await manager.restore(preview,selected:ids.union([bad])); fatalError("Foreign selection accepted") }
            catch BackupManager.Failure.selection {}
        }
        for missing in [false,true] {
            if missing {try fm.removeItem(at:independent.url)} else {try Data("changed".utf8).write(to:independent.url)}
            do { _ = try await manager.restore(sibling,selected:Set(sibling.items.map(\.id))); fatalError("Archive drift accepted") }
            catch BackupManager.Failure.drift {}
        }
        assert(resets == 0 && UserDefaults.standard.saved[explicit] as? String == "light" && Storage.shared.restored.isEmpty)
        let selectiveSummary = try await manager.restore(preview,selected:ids)
        assert(selectiveSummary.lines.contains("Tweaks: 1 added"))
        assert(TweakManager.shared.folders.map(\.id) == [tweakFolder.id])
        assert(try! JSONDecoder().decode([TweakFolder].self,from:Data(contentsOf:fm.tweaksLibrary("folders.json"))).map(\.id) == [tweakFolder.id])
        assert(try! JSONDecoder().decode([ManagedTweak].self,from:Data(contentsOf:fm.tweaksLibrary("library.json"))).map(\.folderId) == [tweakFolder.id])
        let relativePayload = "\(version)/test.dylib"
        assert(try! Data(contentsOf:fm.tweaksLibrary(firstTweak.uuidString).appendingPathComponent(relativePayload)) == Data("one".utf8))
        assert(!fm.fileExists(atPath:fm.tweaksLibrary(secondTweak.uuidString).path))
        assert(resets == 1 && Storage.shared.restored.compactMap(\.identifier) == ["second"])
        assert(Storage.shared.selectedUUID == valid && Storage.shared.selfUpdateUUID == "keep")
        assert(warm.pins.isEmpty && !ignores.isIgnored("safe"),"selective restore failed to refresh warm stores")
        assert(TweakManager.shared.tweaks.map(\.id) == [firstTweak] && UserDefaults.standard.saved[explicit] as? String == "dark")
        let incomplete = root.appendingPathComponent("incomplete")
        try fm.createDirectory(at:incomplete,withIntermediateDirectories:false)
        try JSONEncoder().encode([tweak(UUID())]).write(to:incomplete.appendingPathComponent("library.json"))
        try JSONEncoder().encode([TweakFolder]()).write(to:incomplete.appendingPathComponent("folders.json"))
        do { _ = try TweakManager.shared.mergeFromBackup(tweaksDir:incomplete); fatalError("Missing staged payload reported as restored") }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {}
        assert(TweakManager.shared.tweaks.map(\.id) == [firstTweak])
        assert(UserDefaults.standard.saved[registered] as? Bool == false && UserDefaults.standard.saved[unselected] as? String == "#ffffff")
        Storage.shared.certificates.removeAll { $0.uuid == other }
        _ = try manager.restore(preview,components:[.certificates])
        assert(Storage.shared.selfUpdateUUID == "keep","dangling reference applied")
        print("PASS: explicit preferences, metadata-only export, scoped item selection, drift and certificate eligibility")

        let foreign = root.appendingPathComponent("foreign.featherbackup")
        try Data("feather".utf8).write(to:foreign)
        let renamed = root.appendingPathComponent("foreign.ryukbackup")
        try fm.copyItem(at:foreign,to:renamed)
        var unsupported = native; unsupported.version = 99
        var wrongBrand = native; wrongBrand.format = "Feather"
        let missing = root.appendingPathComponent("missing.ryukbackup")
        try BackupCrypto.seal(PropertyListEncoder().encode(["foreign.json":Data()]),password:"").write(to:missing)
        for url in [foreign,renamed,missing,try fixture(unsupported),try fixture(wrongBrand)] {
            do { _ = try await manager.open(url,password:""); fatalError("Foreign backup admitted") }
            catch BackupManager.Failure.nonNative {}
        }
        func entries() throws -> Set<String> { Set(try fm.contentsOfDirectory(atPath:library.path)) }
        let baseline = try entries()
        ZipWriter.onPack = { withUnsafeCurrentTask { $0?.cancel() } }
        let cancelled = Task { try await manager.makeBackup(password:"test",components:[.settings]) }
        do { _ = try await cancelled.value; fatalError("Published cancelled backup") } catch is CancellationError {}
        ZipWriter.onPack = nil
        assert(try! entries() == baseline)
        ZipWriter.corrupt = true
        do { _ = try await manager.makeBackup(password:"test",components:[.settings]); fatalError("Published invalid sealed backup") }
        catch BackupManager.Failure.nonNative {}
        ZipWriter.corrupt = false
        assert(try! entries() == baseline)
        _ = try await manager.restore(preview,selected:ids.filter { $0.key == .setting(explicit) })
        print("PASS: unsupported archives rejected; cancelled and invalid archives leave no output or staging and preserve another inspection")
    }
}
'''
with tempfile.TemporaryDirectory(prefix='ryuksign-backup-check-') as directory:
    swift = Path(directory) / 'Check.swift'
    binary = Path(directory) / 'check'
    if "--mutate-notify" in sys.argv:
        program = program.replace('(.appearance, .preference, ["appearance"])', '(.appearance, .preference, ["appearance", "notifyFutureFlag"])')
    if "--mutate-reload" in sys.argv:
        assert program.count("AppUpdateChecker.shared.reloadPreferences()") == 1
        program = program.replace("AppUpdateChecker.shared.reloadPreferences()", "")
    swift.write_text(program)
    subprocess.run(['swiftc', '-parse-as-library', str(swift), '-o', str(binary)], check=True)
    if "--mutate-reload" in sys.argv:
        result = subprocess.run([str(binary),directory],capture_output=True,text=True)
        assert result.returncode == 1 and "warm preferences did not reload" in result.stdout, result
        print("KILLED: restore without preference reload")
    elif "--mutate-notify" in sys.argv:
        result = subprocess.run([str(binary), directory], capture_output=True, text=True)
        assert result.returncode == 1 and "FAIL: future notification consent escaped" in result.stdout, result
        print("KILLED: notify wildcard")
    else:
        subprocess.run([str(binary), directory], check=True)
