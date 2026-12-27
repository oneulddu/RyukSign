"""Exercise the signing client's successful HTTP reply path without contacting a server."""
from pathlib import Path
from test_source_updates import declaration
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
source = (ROOT / "RyukSign/Backend/Observable/SelfUpdateManager.swift").read_text()
policy = source[source.index("private static func installURL("):source.index("private func requestServerSign(")]
success = source[source.index("if (200..<300).contains(status)", source.index("private func requestServerSign(")):
                 source.index("let rawBody", source.index("private func requestServerSign("))]

program = '''
import Foundation
extension String { static func localized(_ s: String) -> String { s } }
enum Client {
''' + policy + '''
    static func reply(_ install: String, base: URL) throws -> URL {
        let status = 200, json: [String: Any]? = ["install": install]
''' + success + '''
        fatalError("unreachable HTTP status")
    }
}
''' + r'''
let base = URL(string: "https://sign.rootios.com")!
let prefix = "itms-services://?action=download-manifest&url="
// Same alphabet as the server's URL-safe job token.
let manifest = "https%3A%2F%2Fsign.rootios.com%2Finstall%2FaZ09-_token%2Fmanifest.plist"
func fail(_ message: String) -> Never { fputs("FAIL: \(message)\n", stderr); exit(1) }
for (origin, target) in [
    (base, manifest),
    (base, manifest.replacingOccurrences(of: ".com", with: ".COM%3A443")),
    (URL(string: "https://sign.rootios.com:8443/base")!,
     manifest.replacingOccurrences(of: ".com", with: ".com%3A8443"))
] {
    let url = try Client.reply(prefix + target, base: origin)
    let opened = URLComponents(url: url, resolvingAgainstBaseURL: false)
    guard opened?.scheme == "itms-services",
          opened?.queryItems?.contains(URLQueryItem(name: "action", value: "download-manifest")) == true,
          opened?.queryItems?.first(where: { $0.name == "url" })?.value == target.removingPercentEncoding
    else { fail("valid manifest was not preserved") }
}
for invalid in [
    "https://sign.rootios.com/install",
    "itms-services://?action=other&url=" + manifest,
    "itms-services://?action=download-manifest",
    prefix, prefix + "%", prefix + "%2Frelative",
    prefix + "https%3A%2F%2F",
    prefix + manifest.replacingOccurrences(of: "https", with: "http"),
    prefix + manifest.replacingOccurrences(of: "sign.rootios.com", with: "other.invalid"),
    prefix + manifest.replacingOccurrences(of: ".com", with: ".com.evil.invalid"),
    prefix + manifest.replacingOccurrences(of: ".com", with: ".com%3A8443"),
    prefix + manifest.replacingOccurrences(of: "sign.", with: "user%40sign."),
    prefix + manifest + "&url=https://other.invalid",
    "itms-services://other.invalid?action=download-manifest&url=" + manifest
] {
    do {
        _ = try Client.reply(invalid, base: base)
        fail("accepted \(invalid)")
    } catch let error as NSError {
        guard error.domain == "SelfUpdate", error.code == -6 else { fail("unexpected error: \(error)") }
    }
}
print("Self-update install link validation passed")
'''

flow = source[source.index("private var _flow:"):source.index("private let now:")]
flow += source[source.index("@MainActor\n\tfunc beginUpdate("):source.index("/// IDeviceSwift errors")]
transfer = declaration(source, "private func download(from url:").replace("URLSession.shared", "session")
program += declaration(source, "enum SelfUpdatePhase:") + r'''
final class Wire: URLProtocol {
    static let requests = AsyncStream<Wire>.makeStream()
    static let cancellations = AsyncStream<String>.makeStream()
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { Self.requests.continuation.yield(self) }
    override func stopLoading() { Self.cancellations.continuation.yield(request.url!.lastPathComponent) }
    func finish() {
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Length":"5"])!
        client!.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client!.urlProtocol(self, didLoad: Data("retry".utf8))
        client!.urlProtocolDidFinishLoading(self)
    }
}
struct SelfUpdateRelease { let version: String }
struct CertificatePair { let nickname: String? = "fixture" }
struct Storage {
    static let shared = Self()
    struct Provision { let Name: String? }
    func getProvisionFileDecoded(for certificate: CertificatePair) -> Provision? { nil }
}
enum FileLogger { static func log(_ text:String, category:String) {}; static func error(_ text:String, category:String) {} }
enum Toast { static func error(_ text:String) { fail(text) } }
struct Logger { static let misc = Self(); func error(_ text:String) {} }
struct BackgroundTaskManager {
    let taskName: String, expirationTitle: String, expirationBody: String
    func start() {}; func stop() {}
}
@MainActor final class Updater {
    enum Method { case server, idevice }
    let method = Method.idevice, canSelfInstall = true
    var phase = SelfUpdatePhase.idle, installProgress = 0
    let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [Wire.self]
        return URLSession(configuration: config)
    }()
    func resolvedCertificate() -> CertificatePair? { CertificatePair() }
    static func describe(_ error: Error) -> String { error.localizedDescription }
    func installViaServer(release: SelfUpdateRelease, certificate: CertificatePair) async throws -> Bool { fatalError() }
    var installed: [Data] = []
    func installViaIDevice(release: SelfUpdateRelease, certificate: CertificatePair) async throws {
        phase = .downloading(0)
        let file = try await download(from: URL(string: "https://fixture.invalid/" + release.version)!)
        defer { try? FileManager.default.removeItem(at: file) }
        installed.append(try Data(contentsOf: file))
    }
    var running: Task<Void,Never> { _flow! }
''' + flow + "\n" + transfer + r'''
}
let updater = Updater()
updater.setShown(true)
var requests = Wire.requests.stream.makeAsyncIterator()
var cancellations = Wire.cancellations.stream.makeAsyncIterator()
updater.beginUpdate(to: .init(version:"first"))
let cancelled = updater.running
_ = await requests.next()
updater.endFlow()
updater.beginUpdate(to: .init(version:"second"))
let retry = await requests.next()!
guard await cancellations.next() == "first" else { fail("Wrong transfer cancelled") }
await cancelled.value
guard case .downloading = updater.phase else { fail("Cancelled run replaced retry progress") }
retry.finish()
await updater.running.value
guard updater.phase == .done && updater.installed == [Data("retry".utf8)] else { fail("Retry did not complete independently") }
updater.session.invalidateAndCancel()
print("Self-update cancelled the active download and isolated immediate retry")
'''

with tempfile.TemporaryDirectory() as temp:
    main = Path(temp) / "main.swift"
    main.write_text(program)
    subprocess.run(["swiftc", str(main), "-o", str(main.with_suffix(""))], check=True)
    subprocess.run([str(main.with_suffix(""))], check=True, timeout=20)
