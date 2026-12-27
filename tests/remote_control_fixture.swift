import Foundation
import NIOCore
import ZIPFoundation
import os

private let collected = OSAllocatedUnfairLock(initialState: 0)
extension Data {
	mutating func append(contentsOf bytes: ByteBufferView) {
		collected.withLock { $0 += bytes.count }
		append(contentsOf: Array(bytes))
	}
}

final class MemoryCredentials: RemoteCredentialStorage {
	var payload: Data?
	var writes = 0
	func read() throws -> Data? { payload }
	func write(_ bytes: Data) throws { payload = bytes; writes += 1 }
}
class AppInfoPresentable {
	var name: String? = "Example", identifier: String? = "org.example.app", version: String? = "1"
	var uuid: String? = "00000000-0000-0000-0000-000000000001"
	var isSigned = false
	var signingCertificate: CertificatePair?
	let appDescription = "private raw log"
}
final class CertificatePair {
	let uuid: String? = "00000000-0000-0000-0000-000000000002", nickname: String? = "Fixture"
	let expiration: Date? = Date(timeIntervalSince1970: 2000000000), revoked = false
	let password = "private password", der = "private DER"
}
struct AltSource {
	struct Identity { func uriRepresentation() -> URL { URL(string: "x-coredata://private/source/p1")! } }
	let objectID = Identity()
	let sourceURL: URL?
	let name: String? = "Fixture source", identifier: String? = "fixture"
}
final class Storage {
	static let shared = Storage()
	var apps = [AppInfoPresentable()]
	init() {
		let signed = AppInfoPresentable()
		signed.uuid = "00000000-0000-0000-0000-000000000004"
		signed.isSigned = true
		signed.signingCertificate = CertificatePair()
		apps.append(signed)
	}
	func getCertificate(from app: AppInfoPresentable) -> CertificatePair? { app.signingCertificate }
	var sources = [AltSource(sourceURL: URL(string: "https://example.org/private?access_token=private"))]
	func getAllApps() -> [AppInfoPresentable] { apps }
	func getAllCertificates() -> [CertificatePair] { [CertificatePair()] }
	func selectedCertificate() -> CertificatePair? { CertificatePair() }
	func getSources() -> [AltSource] { sources }
	var revokeFails = false
	func deleteSource(for source: AltSource) throws {
		if revokeFails { throw CocoaError(.fileWriteNoPermission) }
		sources.removeAll()
	}
	func deleteApp(for app: AppInfoPresentable) { apps.removeAll { $0 === app } }
}
struct Options {
	enum Mode { case `default`, onlyModify }
	var signingOption = Mode.default
	static let batchBase = Options()
	func resolved(for app: AppInfoPresentable) -> Self { self }
}
enum FR {
	static var operations: [String] = []
	static var hold = false
	static var finish: (() -> Void)?
	static func signPackageFile(_ app: AppInfoPresentable, using options: Options, icon: Any?, certificate: CertificatePair?,
								completion: @escaping (Result<AppInfoPresentable, Error>) -> Void) {
		operations.append("gate:\(options.signingOption):\(certificate?.uuid ?? "-")")
		if hold {
			hold = false
			finish = { completion(.failure(RemoteFailure(400))) }
			return
		}
		if options.signingOption == .default { completion(.failure(RemoteFailure(400))); return }
		let signed = AppInfoPresentable()
		signed.uuid = "00000000-0000-0000-0000-000000000003"
		signed.isSigned = true
		Storage.shared.apps.append(signed)
		completion(.success(signed))
	}
	static func handlePackageFile(_ file: URL, policy: ArchiveImportPolicy, completion: (Result<AppInfoPresentable, Error>) -> Void) {
		precondition(policy == .remoteCLI)
		operations.append("import:\((try? Data(contentsOf: file).count) ?? -1)")
		completion(.success(AppInfoPresentable()))
	}
	static func handleSource(_ string: String, showAlerts: Bool, allowGitHubRepository: Bool, completion: (Result<String, Error>) -> Void) {
		operations.append("source:\(string)")
		Storage.shared.sources = [AltSource(sourceURL: URL(string: string))]
		completion(.success("fixture"))
	}
}
struct AnyApp {
	let base: AppInfoPresentable
	let archive: Bool
	var id: String { base.uuid! }
}
struct AppOffload {
	static var shared = Self()
	var offloaded = false
	func contains(_ app: AppInfoPresentable) -> Bool { offloaded }
}
enum Toast { static func error(_ text: String) {} }
struct OffloadedError: Error {}
struct JobActivity { static let shared = Self(); func extendInstall(remaining: Int) {} }
struct InstallQueueWindow { static let shared = Self(); func ensure() {} }
final class InstallQueue {
	static let shared = InstallQueue()
	var apps = [AnyApp](), isSheetPresented = false
	let index = 0, isFinished = false
	func _reset() { apps = [] }
	func activate() { FR.operations.append("install:\(apps.last!.id)") }
}

@main struct Fixture {
	@MainActor static func main() async throws {
		setbuf(stdout, nil)
		var time: TimeInterval = 0
		let storage = MemoryCredentials(), library = RemoteControlLibrary()
		let auth = RemoteControlAuthStore(storage: storage)
		let capacity = OSAllocatedUnfairLock<Int64?>(initialState: .max)
		let c = RemoteControlCoordinator(auth: auth, library: library, uploadDirectory: URL(fileURLWithPath: CommandLine.arguments[1]),
										 availableBytes: { _ in capacity.withLock { $0 } }, now: { time })
		defer { c.stop() }
		func send(_ value: [String: Any]) throws {
			let data = try JSONSerialization.data(withJSONObject: value)
			print(String(decoding: data, as: UTF8.self))
		}
		try send(["active": c.port != nil])
		while let line = await Task.detached(operation: { readLine() }).value {
			let args = line.components(separatedBy: " ")
			var result: [String: Any] = [:]
			switch args[0] {
			case "start":
				if args.count == 1 { try c.listen(on: 0) }
				else { try c.start(port: Int(args[1])!, reservedPort: 8080) }
				result = ["port": c.port!]
			case "stop": c.stop()
			case "offload": AppOffload.shared.offloaded = args[1] == "on"
			case "capacity": capacity.withLock { $0 = Int64(args[1]) }
			case "collected": result = ["bytes": collected.withLock { $0 }]
			case "execute":
				do {
					let id = UUID(uuidString: args[2])!
					switch args[1] {
					case "install": try library.install(id: id)
					case "deleteApp": try library.deleteApp(id: id)
					case "deleteSource": try library.deleteSource(id: id)
					default: _ = try library.addSource(url: URL(string: "https://example.org")!)
					}
					result = ["status": 200]
				} catch let failure as RemoteFailure { result = ["status": failure.status] }
			case "port-policy":
				let configured = c.reservedPorts.configured
				result = ["configured": (try? c.reservedPorts.validate(webManagerPort: configured)) == nil,
						  "active": (try? c.reservedPorts.validate(webManagerPort: c.port!)) == nil]
			case "advance": time += Double(args[1])!
			case "prompt":
				if let p = c.prompt { result = ["pairingId": p.id.uuidString, "clientName": p.clientName, "scope": p.scope.rawValue, "approvalCode": p.approvalCode] }
			case "approve", "deny":
				if let p = c.prompt { c.decide(p, approve: args[0] == "approve") }
			case "alter":
				let p = c.prompt!, field = args[1]
				c.decide(.init(id: field == "id" ? UUID() : p.id, clientName: field == "name" ? "Other" : p.clientName,
							   scope: field == "scope" ? .admin : p.scope, approvalCode: field == "code" ? "-" : p.approvalCode,
							   secretHash: field == "hash" ? Data() : p.secretHash), approve: true)
			case "store": result = ["bytes": storage.payload!.base64EncodedString()]
			case "revoke": try auth.revoke(auth.clients.first { $0.clientName == args[1] }!.id)
			case "revoke-all": try auth.revoke(nil)
			case "effects": result = ["operations": FR.operations]
			case "hold-job": FR.hold = true
			case "revocation-failure": Storage.shared.revokeFails = args[1] == "on"
			case "release-job": FR.finish!(); FR.finish = nil
			case "writes": result = ["writes": storage.writes, "used": auth.clients.compactMap { $0.lastUsedAt == nil ? nil : $0.clientName }]
			case "quit": return
			default: throw RemoteFailure(400)
			}
			try send(result)
		}
	}
}
