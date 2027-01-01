"""Exercise the inspector and unattended signing entry point on disposable app bundles."""
from pathlib import Path
import argparse
from datetime import datetime
import json
import os
import plistlib
import shutil
import struct
import subprocess
import tempfile
import uuid

root = Path(__file__).resolve().parents[1]
utilities = root / 'RyukSign/Utilities'
parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('--checkouts', type=Path,
                    default=Path(tempfile.gettempdir()) / 'ryuksign-packaging-build/SourcePackages/checkouts')
checkouts = parser.parse_args().checkouts.resolve()

platform = r'''
import Foundation
import CMachOUtils
extension String {
    static func localized(_ value: String) -> String { value }
    static func localized(_ value: String, arguments: CVarArg...) -> String { String(format: value, arguments: arguments) }
}
let work = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
extension URL {
    static var documentsDirectory: URL {
        dispatchPrecondition(condition: .notOnQueue(.main))
        return work
    }
}
struct AppInfoPresentable {
    let name: String? = "Example", uuid: String? = "05AE204F-E9FC-4078-A116-3998170AAC31"
    let isSigned = false
}
struct Options {
    enum SigningOption { case `default`, onlyModify }
    enum Minimum: String { case `default`, v16 = "16.0" }
    var appAppearance = Minimum.default
    var fileSharing = false, itunesFileSharing = false, proMotion = false, gameMode = false, ipadFullscreen = false
    var experiment_disableLiquidGlass = false, experiment_supportLiquidGlass = false, removeURLScheme = false
    var appIdentifier: String?, appName: String?, appVersion: String?, infoPlistOverrides: Data?, infoPlistRemovals: [String]?
    var signingOption = SigningOption.default
    var minimumAppRequirement = Minimum.default
}
struct CertificatePair {
    var revoked = false; var expiration: Date?; var nickname: String? = "Example Cert"
    var fixture = "valid"; var password: String? = "scope-b"
    var uuid: String? {
        MainActor.preconditionIsolated()
        precondition(Self.allowCredentialLookup, "modify-only attempted a credential lookup")
        return Self.ids[fixture]!
    }
    static var allowCredentialLookup = true
    static var ids: [String: String] = [:]
}
struct MobileGestalt { func getStringForName(_ name: String) -> String? { nil } }
struct UIDevice { static let current = UIDevice(); let systemVersion = "17.0" }
struct Storage {
    enum FileRequest: String { case provision = "mobileprovision", certificate = "p12" }
    func getUuidDirectory(for cert: CertificatePair) -> URL? {
        cert.uuid.map { work.appendingPathComponent("Certificates").appendingPathComponent($0) }
    }
    func getFile(_ kind: FileRequest, from cert: CertificatePair) -> URL? {
        getUuidDirectory(for: cert)?.appendingPathComponent(kind == .certificate ? "identity.p12" : "profile.mobileprovision")
    }
    func getProvisionFileDecoded(for cert: CertificatePair) -> Certificate? {
        getFile(.provision, from: cert).flatMap { CertificateReader($0).decoded }
    }
}
struct UIImage {}
struct Signed {}
enum SigningFileHandlerError: Error { case appNotFound }
class SigningLog {
    static let shared = SigningLog()
    var lines: [String] = []
    func reset() { lines = [] }
    func info(_ message: String) { lines.append(message) }
    func error(_ message: String) { lines.append(message) }
    func success(_ message: String) { lines.append(message) }
}
struct BackgroundTaskManager {
    let taskName: String, expirationTitle: String, expirationBody: String
    func start() {}
    func stop() {}
}
enum EscapeScanGate { enum Review { case ask, hold } }
final class InstallHistory {
    enum Event { case signed }
    static let shared = InstallHistory()
    func record(_ app: Signed, _ event: Event) {}
}
class SigningHandler {
    static var started = 0
    let mode: Options.SigningOption
    init(app: AppInfoPresentable, options: Options, escapeReview: EscapeScanGate.Review) { Self.started += 1; mode = options.signingOption }
    func commitDurableOutput(_ signed: Signed) {}
    var appCertificate: CertificatePair?, appIcon: UIImage?
    var signedApp: Signed? { Signed() }
    func copy() async throws {}
    func modify() async throws { check(mode != .onlyModify || appCertificate == nil, "modify-only handler received a certificate") }
    func clean() async throws {}
}
enum LibraryReplacement {
    static func signingIsDurable(_ app: AppInfoPresentable) -> Bool { true }
}
'''

checks = r'''
func check(_ condition: Bool, _ failure: String) {
    if !condition { print("FAIL: \(failure)"); exit(1) }
}
@main struct Check {
    @MainActor static func main() async throws {
        CertificatePair.ids = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: work.appendingPathComponent("directoryIDs.json")))
        let app = AppInfoPresentable()
        let bundle = work.appendingPathComponent("Unsigned").appendingPathComponent(app.uuid!).appendingPathComponent("Example.app")
        let binary = bundle.appendingPathComponent("Example")
        func useBinary(_ fixture: String) throws {
            try Data(contentsOf: work.appendingPathComponent(fixture)).write(to: binary)
        }
        let expected = try JSONDecoder().decode([String: Int64].self, from: Data(contentsOf: work.appendingPathComponent("sizes.json")))
        try useBinary("thin")
        let inspection = AppInspector.inspect(bundle)
        check(Dictionary(uniqueKeysWithValues: inspection.sizeBreakdown.map { ($0.label, $0.bytes) }) == expected, "wrong size breakdown")
        check(inspection.totalBytes == expected.values.reduce(0, +), "external content counted")
        check(AppInspector.size(of: bundle) == inspection.totalBytes, "recursive size followed a link")
        check(AppInspector.size(of: bundle.appendingPathComponent("external")) == 0, "root link followed")
        check(inspection.watchApp?.bytes == 5 && inspection.frameworks.map(\.name) == ["Demo"], "embedded bundles")
        check(inspection.extensions.map(\.name) == ["Widget"] && inspection.extensions.first?.detail == "com.apple.widgetkit-extension", "extension metadata")
        check(inspection.architectures == ["arm64"] && inspection.encryptionStatus == .clear, "thin clear executable")
        check(inspection.permissions.map(\.name) == ["Camera"] && inspection.permissions.first?.reason == "Scan a page", "permission")
        check(inspection.urlSchemes == ["demo"] && inspection.backgroundModes == ["Audio"] && inspection.supportsFiles, "features")
        check(inspection.languages == [Locale.current.localizedString(forIdentifier: "ko") ?? "ko"], "localizations")
        check(inspection.devices == ["iPhone", "iPad"] && inspection.builtWithXcode == "Xcode 16.2" && inspection.minimumOS == "18.0", "build metadata")
        for fixture in ["fat", "fat64"] {
            try useBinary(fixture)
            let universal = AppInspector.inspect(bundle)
            check(universal.architectures == ["arm64", "i386"] && universal.encryptionStatus == .encrypted, "universal \(fixture)")
        }
        try useBinary("past-count")
        let historical = AppInspector.inspect(bundle)
        check(historical.architectures == ["i386", "arm64"] && historical.encryptionStatus == .encrypted, "historical arm64 slice missing")
        try Data("invalid".utf8).write(to: binary)
        check(AppInspector.inspect(bundle).encryptionStatus == .invalid, "invalid binary called clear")
        try FileManager.default.removeItem(at: binary)
        check(AppInspector.inspect(bundle).encryptionStatus == .invalid, "missing binary called clear")
        let appIssues = await AppCompatibility.issues(for: app, certificate: nil, options: Options(signingOption: .onlyModify))
        check(appIssues.contains(.unreadableExecutable) && !appIssues.contains(.encrypted), "missing executable warning")
        try useBinary("fat")
        var edits = Options(signingOption: .onlyModify, minimumAppRequirement: .v16)
        edits.infoPlistOverrideDict = ["MinimumOSVersion": "21.0"]
        func versionAdvice() async -> [AppCompatibility.Issue] {
            await AppCompatibility.issues(for: app, certificate: nil, options: edits).filter {
                if case .needsNewerIOS = $0 { return true }; return false
            }
        }
        check(await versionAdvice() == [.needsNewerIOS("21.0")], "plist override did not raise minimum")
        edits.infoPlistRemovals = ["MinimumOSVersion"]
        check(await versionAdvice().isEmpty, "removed minimum still warned")
        edits.minimumAppRequirement = .default
        edits.infoPlistRemovals = nil
        edits.infoPlistOverrideDict = ["MinimumOSVersion": "15.0"]
        check(await versionAdvice().isEmpty, "lowered minimum still warned")
        let profile = AppCompatibility.SigningProfile(ExpirationDate: .distantFuture, TeamIdentifier: ["TEST"], ProvisionedDevices: ["AbCd"], ProvisionsAllDevices: nil)
        check(await Task.detached { AppCompatibility.deviceIsListed(in: profile) }.value == nil, "absent UDID")
        let pairing = work.appendingPathComponent("pairingFile.plist")
        try Data("bad plist".utf8).write(to: pairing)
        check(await Task.detached { AppCompatibility.deviceUDID() }.value == nil, "unreadable pairing")
        try PropertyListSerialization.data(fromPropertyList: ["UDID": "abCD"], format: .binary, options: 0).write(to: pairing)
        check(await Task.detached { AppCompatibility.deviceIsListed(in: profile) }.value == true, "case-insensitive UDID")
        check(CertificateReader(work.appendingPathComponent("display")).decoded?.Name == "Display", "attached CMS display profile not decoded")
        let storage = Storage(), pair = CertificatePair(fixture: "multi")
        let wrong = work.appendingPathComponent("wrong-leaf"), right = work.appendingPathComponent("right-leaf")
        do {
            try storage.addProfile(wrong, to: pair)
            fatalError("shared secondary developer certificate authorized the wrong identity")
        } catch ProvisioningProfile.Failure.otherCertificate {}
        var unreadable = pair
        unreadable.password = "incorrect"
        do {
            try storage.addProfile(right, to: unreadable)
            fatalError("unreadable signing identity accepted")
        } catch ProvisioningProfile.Failure.unreadable {}
        try storage.addProfile(right, to: pair)
        let folder = storage.getUuidDirectory(for: pair)!.appendingPathComponent("Profiles")
        try FileManager.default.copyItem(at: wrong, to: folder.appendingPathComponent("stale.mobileprovision"))
        check(storage.profiles(for: pair).map(\.id) == ["fixture", "right"], "wrong leaf selectable after restore")
        check(storage.profiles(for: unreadable).map(\.id) == ["fixture"], "extras selectable with unreadable identity")
        for file in ["loose", "corrupt-profile", "detached"] {
            check(CertificateReader(work.appendingPathComponent(file)).decoded == nil, "display accepted \(file)")
        }
        check(AppCompatibility.isVersion("17.10", newerThan: "17.9") && !AppCompatibility.isVersion("17", newerThan: "17.0.0")
              && !AppCompatibility.isVersion("17.3", newerThan: "18"), "component-wise version comparison")
        func sign(_ mode: Options.SigningOption, _ cert: CertificatePair?) async -> Result<Signed, Error> {
            var completions = 0
            let result: Result<Signed, Error> = await withCheckedContinuation { continuation in
                FR.signPackageFile(app, using: Options(signingOption: mode), icon: nil, certificate: cert) {
                    MainActor.preconditionIsolated()
                    completions += 1
                    continuation.resume(returning: $0)
                }
            }
            check(completions == 1, "signing completion count")
            return result
        }
        func blocked(_ mode: Options.SigningOption, _ cert: CertificatePair?) async -> [AppCompatibility.Issue] {
            let before = SigningHandler.started
            let result = await sign(mode, cert)
            check(before == SigningHandler.started, "blocking issue reached SigningHandler")
            guard case .failure(let error as AppCompatibilityError) = result, !error.localizedDescription.isEmpty else {
                check(false, "missing compatibility error"); return []
            }
            return error.issues
        }
        check(await blocked(.default, nil) == [.missingCertificate], "missing certificate not blocked")
        let name = "Example Cert"
        let cases: [(CertificatePair, [AppCompatibility.Issue])] = [
            (.init(fixture: "no-directory"), [.missingIdentity, .missingProfile]),
            (.init(fixture: "file-not-directory"), [.unusableIdentity, .invalidProfile]),
            (.init(fixture: "unreadable-directory"), [.unusableIdentity, .invalidProfile]),
            (.init(fixture: "no-key"), [.missingIdentity]), (.init(fixture: "no-profile"), [.missingProfile]),
            (.init(fixture: "corrupt.p12"), [.unusableIdentity]), (.init(password: "incorrect"), [.unusableIdentity]),
            (.init(fixture: "modern.p12", password: "incorrect"), [.unusableIdentity]),
            (.init(fixture: "modern-cert-only.p12"), [.unusableIdentity]),
            (.init(fixture: "valid", password: nil), [.unusableIdentity]),
            (.init(fixture: "cert-only.p12"), [.unusableIdentity]), (.init(fixture: "unsupported.p12"), [.unusableIdentity]),
            (.init(fixture: "unreadable.p12"), [.unusableIdentity]), (.init(fixture: "directory.p12"), [.unusableIdentity]),
            (.init(fixture: "expired.p12"), [.certificateExpired(name)]), (.init(fixture: "future.p12"), [.identityNotYetValid(name)]),
            (.init(expiration: .distantFuture, fixture: "expired-profile"), [.profileExpired(name)]),
            (.init(revoked: true), [.certificateRevoked(name)]),
            (.init(fixture: "corrupt-and-missing"), [.unusableIdentity, .missingProfile])
        ]
        for (pair, issues) in cases { check(await blocked(.default, pair) == issues, "wrong failure for \(issues)") }
        for file in ["loose", "corrupt-profile", "detached", "bad-plist", "no-expiry", "no-team", "blank-team", "directory.mobileprovision", "unreadable-profile", "wrong-content", "trailing-data"] {
            check(await blocked(.default, .init(fixture: file)) == [.invalidProfile], "accepted invalid profile \(file)")
        }
        for pair in [CertificatePair(expiration: .distantPast), .init(fixture: "empty-password.p12", password: nil),
                     .init(fixture: "legacy.p12"), .init(fixture: "modern.p12")] {
            guard case .success = await sign(.default, pair) else { check(false, "valid disk credentials refused: \(pair.fixture)"); return }
        }
        for file in ["enterprise", "listed"] {
            let issues = await AppCompatibility.issues(for: app, certificate: .init(fixture: file), options: Options())
            check(!issues.contains(.deviceNotInProfile(name)), "device incorrectly excluded")
        }
        let broken = CertificatePair(revoked: true, fixture: "corrupt-and-missing")
        CertificatePair.allowCredentialLookup = false
        let expectedWarnings: [AppCompatibility.Issue] = [.encrypted, .needsNewerIOS("18.0")]
        let issues = await AppCompatibility.issues(for: app, certificate: broken, options: Options(signingOption: .onlyModify))
        check(issues == expectedWarnings, "modify-only must report only bundle advice")
        guard case .success = await sign(.onlyModify, broken) else { check(false, "modify-only refused broken credentials"); return }
        check(expectedWarnings.allSatisfy { SigningLog.shared.lines.contains($0.message) }, "unattended warnings not logged")
        CertificatePair.allowCredentialLookup = true
        for (path, replacement, failure) in [("identity.p12", "corrupt.p12", AppCompatibility.Issue.unusableIdentity),
                                              ("profile.mobileprovision", "expired-profile", .profileExpired(name))] {
            let changing = work.appendingPathComponent("Certificates").appendingPathComponent(CertificatePair().uuid!).appendingPathComponent(path)
            let original = try Data(contentsOf: changing)
            let advisory = await AppCompatibility.issues(for: app, certificate: .init(), options: Options())
            check(!advisory.contains { $0.isBlocking(for: .default) }, "advisory blocked valid files")
            try Data(contentsOf: work.appendingPathComponent(replacement)).write(to: changing, options: .atomic)
            check(await blocked(.default, .init()) == [failure], "execution did not recheck replaced file")
            try original.write(to: changing, options: .atomic)
        }
        guard case .success = await sign(.default, CertificatePair()) else { check(false, "warnings blocked default signing"); return }
        check(SigningLog.shared.lines.contains(AppCompatibility.Issue.encrypted.message), "encrypted warning not logged")
        check(SigningLog.shared.lines.contains(AppCompatibility.Issue.deviceNotInProfile("Example Cert").message), "profile warning not logged for signing")
        let huge = bundle.appendingPathComponent("sparse")
        try Data().write(to: huge)
        let file = try FileHandle(forWritingTo: huge)
        let capacity = try bundle.resourceValues(forKeys: [.volumeTotalCapacityKey]).volumeTotalCapacity!
        try file.truncate(atOffset: UInt64(capacity))
        try file.close()
        for mode in [Options.SigningOption.default, .onlyModify] {
            let issues = await blocked(mode, mode == .default ? CertificatePair() : broken)
            check(issues.contains { if case let .lowStorage(needed, free) = $0 { return needed > free }; return false }, "storage not blocked")
        }
        print("PASS: inspector metadata and symlink-safe size; three encryption states; unattended signing and mode-aware gate")
    }
}
'''

with tempfile.TemporaryDirectory(prefix='ryuksign-inspection-') as temporary:
    work = Path(temporary)
    def openssl(*args):
        subprocess.run(['openssl', *args], cwd=work, check=True, stdout=subprocess.DEVNULL)
    openssl('req', '-new', '-newkey', 'rsa:2048', '-nodes', '-subj', '/CN=Scope B Fixture',
            '-keyout', 'key.pem', '-out', 'leaf.csr')
    openssl('x509', '-req', '-in', 'leaf.csr', '-signkey', 'key.pem', '-days', '365', '-out', 'valid.pem')
    (work / 'index').touch()
    (work / 'serial').write_text('01\n')
    (work / 'index.attr').write_text('unique_subject = no\n')
    (work / 'ca.cnf').write_text('[ca]\ndefault_ca=fixture\n[fixture]\ndatabase=index\nserial=serial\n'
                                'new_certs_dir=.\ndefault_md=sha256\npolicy=policy\n[policy]\ncommonName=supplied\n')
    openssl('ca', '-batch', '-selfsign', '-config', 'ca.cnf', '-cert', 'valid.pem', '-keyfile', 'key.pem',
            '-in', 'leaf.csr', '-startdate', '190101000000Z', '-enddate', '200101000000Z', '-out', 'expired.pem')
    openssl('ca', '-batch', '-selfsign', '-config', 'ca.cnf', '-cert', 'valid.pem', '-keyfile', 'key.pem',
            '-in', 'leaf.csr', '-startdate', '20900101000000Z', '-enddate', '20910101000000Z', '-out', 'future.pem')
    for name in ('valid', 'expired', 'future'):
        openssl('pkcs12', '-export', '-in', name + '.pem', '-inkey', 'key.pem', '-out', name + '.p12',
                '-passout', 'pass:scope-b', '-certpbe', 'PBE-SHA1-3DES', '-keypbe', 'PBE-SHA1-3DES', '-macalg', 'sha1')
    for name, password, cipher in [('empty-password', '', 'PBE-SHA1-3DES'), ('legacy', 'scope-b', 'PBE-SHA1-RC2-40'),
                                  ('modern', 'scope-b', 'AES-256-CBC')]:
        openssl('pkcs12', '-export', '-in', 'valid.pem', '-inkey', 'key.pem', '-out', name + '.p12',
                '-passout', 'pass:' + password, '-certpbe', cipher, '-keypbe', cipher)
    openssl('pkcs12', '-export', '-in', 'valid.pem', '-nokeys', '-out', 'cert-only.p12', '-passout', 'pass:scope-b')
    openssl('pkcs12', '-export', '-in', 'valid.pem', '-nokeys', '-out', 'modern-cert-only.p12',
            '-passout', 'pass:scope-b', '-certpbe', 'AES-256-CBC')
    openssl('ecparam', '-name', 'secp256k1', '-genkey', '-out', 'ec.key')
    openssl('req', '-new', '-x509', '-key', 'ec.key', '-out', 'ec.pem', '-subj', '/CN=Unsupported curve')
    openssl('pkcs12', '-export', '-inkey', 'ec.key', '-in', 'ec.pem', '-out', 'unsupported.p12', '-passout', 'pass:scope-b')
    openssl('pkcs12', '-in', 'unsupported.p12', '-passin', 'pass:scope-b', '-clcerts', '-nokeys', '-out', 'unsupported-leaf.pem')
    assert b'BEGIN CERTIFICATE' in (work / 'unsupported-leaf.pem').read_bytes()
    (work / 'corrupt.p12').write_bytes(b'not a pkcs12')
    shutil.copy(work / 'valid.p12', work / 'unreadable.p12')
    (work / 'unreadable.p12').chmod(0)
    base = {'ExpirationDate': datetime(2090, 1, 1), 'TeamIdentifier': ['TEST'], 'ProvisionedDevices': ['different']}
    display = dict(base, Name='Display', AppIDName='Example', CreationDate=datetime(2020, 1, 1), Platform=['iOS'],
                   TeamName='Example', TimeToLive=100, UUID='fixture', Version=1, **{'DER-Encoded-Profile': b'abc'})
    (work / 'loose').write_bytes(plistlib.dumps(display))
    (work / 'corrupt-profile').write_bytes(b'broken' + plistlib.dumps(display))
    for name in ['valid', 'expired', 'future']:
        openssl('x509', '-in', name + '.pem', '-outform', 'DER', '-out', name + '.der')
    a, b, c = [(work / (name + '.der')).read_bytes() for name in ['valid', 'expired', 'future']]
    for name, fields in [('profile', base), ('display', display), ('detached', display), ('bad-plist', None),
                         ('multi', dict(display, DeveloperCertificates=[a, b])),
                         ('wrong-leaf', dict(display, UUID='wrong', DeveloperCertificates=[b, c])),
                         ('right-leaf', dict(display, UUID='right', DeveloperCertificates=[a])),
                         ('no-expiry', {'TeamIdentifier': ['TEST']}), ('no-team', {'ExpirationDate': base['ExpirationDate']}),
                         ('blank-team', dict(base, TeamIdentifier=['   ', 'TEST'])), ('enterprise', dict(base, ProvisionsAllDevices=True)),
                         ('listed', dict(base, ProvisionedDevices=['ABCD'])), ('expired-profile', dict(base, ExpirationDate=datetime(2019, 1, 1)))]:
        (work / 'embedded.plist').write_bytes(plistlib.dumps(fields) if fields else b'bad plist')
        openssl('cms', '-sign', '-binary', '-in', 'embedded.plist', '-signer', 'valid.pem', '-inkey', 'key.pem',
                '-outform', 'DER', '-out', name, *([] if name == 'detached' else ['-nodetach']))
    signed = (work / 'profile').read_bytes()
    data_oid = bytes.fromhex('06092a864886f70d010701')
    assert data_oid in signed
    (work / 'wrong-content').write_bytes(signed.replace(data_oid, data_oid[:-1] + b'\x03', 1))
    (work / 'trailing-data').write_bytes(signed + b'X')
    shutil.copy(work / 'profile', work / 'unreadable-profile')
    (work / 'unreadable-profile').chmod(0)
    directory_ids = {}
    def cert_dir(label, key='valid.p12', profile='profile'):
        directory_ids[label] = str(uuid.uuid4())
        directory = work / 'Certificates' / directory_ids[label]
        if label == 'no-directory':
            return
        if label == 'file-not-directory':
            directory.touch()
            return
        directory.mkdir()
        for source, target in [(key, 'identity.p12'), (profile, 'profile.mobileprovision')]:
            if source == 'directory':
                (directory / target).mkdir()
            elif source is not None:
                os.link(work / source, directory / target)
        if label == 'unreadable-directory':
            directory.chmod(0)
    (work / 'Certificates').mkdir()
    for label in ['valid', 'no-directory', 'file-not-directory', 'unreadable-directory']:
        cert_dir(label)
    cert_dir('no-key', key=None)
    cert_dir('multi', profile='multi')
    cert_dir('no-profile', profile=None)
    cert_dir('corrupt-and-missing', key='corrupt.p12', profile=None)
    cert_dir('directory.p12', key='directory')
    cert_dir('directory.mobileprovision', profile='directory')
    for key in work.glob('*.p12'):
        cert_dir(key.name, key=key.name)
    for profile in ['loose', 'corrupt-profile', 'detached', 'bad-plist', 'no-expiry', 'no-team', 'blank-team',
                    'unreadable-profile', 'wrong-content', 'trailing-data', 'expired-profile', 'enterprise', 'listed']:
        cert_dir(profile, profile=profile)
    (work / 'directoryIDs.json').write_text(json.dumps(directory_ids))
    bundle = work / 'Unsigned/05AE204F-E9FC-4078-A116-3998170AAC31/Example.app'
    sizes = {}
    def add(path, data, category):
        target = bundle / path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes(data)
        sizes[category] = sizes.get(category, 0) + len(data)
    add('Info.plist', plistlib.dumps(dict(CFBundleExecutable='Example', NSCameraUsageDescription='Scan a page',
        CFBundleURLTypes=[dict(CFBundleURLSchemes=['demo'])], UIBackgroundModes=['audio'], UIFileSharingEnabled=True,
        MinimumOSVersion='18.0', DTXcode='1620', UIDeviceFamily=[1, 2])), 'Other Files')
    add('Assets.car', b'icons', 'Images and Icons')
    add('Frameworks/Demo.framework/code', b'code', 'Frameworks')
    add('Watch/Example.app/code', b'watch', 'Apple Watch App')
    add('PlugIns/Extension.appex/Info.plist', plistlib.dumps(dict(CFBundleDisplayName='Widget',
        NSExtension=dict(NSExtensionPointIdentifier='com.apple.widgetkit-extension'))), 'Extensions')
    add('ko.lproj/text', b'abc', 'Languages')
    (bundle / 'Base.lproj').mkdir()
    (work / 'outside').write_bytes(b'external bytes')
    (bundle / 'external').symlink_to(work / 'outside')
    (bundle / 'Frameworks/Demo.framework/loop').symlink_to(bundle)
    (bundle / 'Extensions').symlink_to(work)
    thin = struct.pack('<8I', 0xfeedfacf, 0x100000c, 0, 2, 0, 0, 0, 0)
    second = struct.pack('>12I', 0xfeedface, 7, 0, 2, 1, 20, 0, 0x21, 20, 0, 0, 1)
    add('Example', thin, 'App Code')
    (work / 'thin').write_bytes(thin)
    i386 = struct.pack('<7I', 0xfeedface, 7, 3, 2, 0, 0, 0)
    arm64 = struct.pack('<14I', 0xfeedfacf, 0x100000c, 0, 2, 1, 24, 0, 0, 0x2c, 24, 0, 0, 1, 0)
    (work / 'past-count').write_bytes(struct.pack('>12I', 0xcafebabe, 1, 7, 3, 48, len(i386), 0,
                                                 0x100000c, 0, 48 + len(i386), len(arm64), 0) + i386 + arm64)
    for name, endian, fmt, offset, magic in [('fat', '>', '5I', 48, 0xcafebabe), ('fat64', '<', '2I2Q2I', 72, 0xcafebabf)]:
        extra = [0] if name == 'fat64' else []
        (work / name).write_bytes(struct.pack(endian + '2I', magic, 2)
            + struct.pack(endian + fmt, 0x100000c, 0, offset, len(thin), 0, *extra)
            + struct.pack(endian + fmt, 7, 0, offset + len(thin), len(second), 0, *extra) + thin + second)
    (work / 'sizes.json').write_text(json.dumps(sizes))
    sources = ''
    for path in ['RyukSign/Extensions/FileManager+documents.swift', 'NimbleKit/Sources/NimbleExtensions/FileManager/FileManager+shortcuts.swift']:
        sources += (root / path).read_text() + '\n'
    for name in ['AppInspector', 'AppCompatibility', 'ProvisioningProfile', 'CertificateReader/CertificateReader', 'CertificateReader/Models/CertificateModel', 'AnyCodable']:
        sources += (utilities / f'{name}.swift').read_text().replace('import NimbleExtensions', '').replace('import UIKit', '') + '\n'
    plan = (utilities / 'InfoPlistPlan.swift').read_text()
    sources += plan.split('// MARK: - Merged view')[0] + plan.split('// MARK: - Extension: Overrides')[1]
    signer = (utilities / 'Handlers/ZsignHandler.swift').read_text()
    sources += signer[signer.index('struct SigningValidationError'): ] + '\n'
    workflow = (utilities / 'FR.swift').read_text()
    sources += 'enum FR {\n' + workflow[workflow.index('\tstatic func signPackageFile'):workflow.index('\tstatic func handleCertificateFiles')] + '}\n'
    src = work / 'Sources'
    (src / 'Check').mkdir(parents=True)
    source = src / 'Check/Check.swift'
    source.write_text(platform + sources + checks)
    headers = src / 'CMachOUtils/include'
    headers.mkdir(parents=True)
    shutil.copy(utilities / 'MachO/MachOUtils.h', headers)
    shutil.copy(utilities / 'MachO/MachOUtils.m', headers.parent)
    shutil.copy(utilities / 'CertificateReader/ProvisionContent.h', headers)
    shutil.copy(utilities / 'CertificateReader/ProvisionContent.m', headers.parent)
    (work / 'Package.swift').write_text('''// swift-tools-version:5.9
import PackageDescription
let package = Package(name: "InspectionCheck", platforms: [.macOS("15.0")],
    dependencies: [''' + ', '.join('.package(path: ' + json.dumps(str(p)) + ')' for p in
                                  [root / 'ZIPFoundation', checkouts / 'OpenSSL', checkouts / 'swift-certificates']) + '''],
    targets: [
        .target(name: "CMachOUtils", dependencies: [.product(name: "OpenSSL", package: "OpenSSL")], cSettings: [.unsafeFlags(["-fmodules", "-fobjc-arc"])]),
        .executableTarget(name: "Check", dependencies: ["CMachOUtils", .product(name: "ZIPFoundation", package: "ZIPFoundation"), .product(name: "X509", package: "swift-certificates")])
    ])
''')
    subprocess.run(['xcrun', '--sdk', 'macosx', 'swift', 'run', '--quiet', '--package-path', work, 'Check', work],
                   env=dict(os.environ, SWIFTCI_USE_LOCAL_DEPS='1'), check=True)
