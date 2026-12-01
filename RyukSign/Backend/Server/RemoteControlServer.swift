import Foundation
import NIOCore
import NIOPosix
import NIOHTTP1
import ZIPFoundation

private enum RemoteRoute: CaseIterable {
	case request, redeem, status, apps, sources, certificates, job, sign, upload, addSource, deleteSource, deleteApp, install

	var policy: (HTTPMethod, String, RemoteScope?) {
		switch self {
		case .request: return (.POST, "pair/request", nil)
		case .redeem: return (.POST, "pair/redeem", nil)
		case .status: return (.GET, "status", .read)
		case .apps: return (.GET, "apps", .read)
		case .sources: return (.GET, "sources", .read)
		case .certificates: return (.GET, "certificates", .read)
		case .job: return (.GET, "jobs/:id", .read)
		case .sign: return (.POST, "apps/:id/sign", .sign)
		case .upload: return (.POST, "apps/import", .sign)
		case .addSource: return (.POST, "sources", .admin)
		case .deleteSource: return (.DELETE, "sources/:id", .admin)
		case .deleteApp: return (.DELETE, "apps/:id", .admin)
		case .install: return (.POST, "apps/:id/install", .admin)
		}
	}

	static func match(_ head: HTTPRequestHead) throws -> (RemoteRoute, UUID?) {
		let prefix = "/api/v1/"
		guard head.uri.hasPrefix(prefix) else { throw RemoteFailure(404) }
		let path = head.uri.dropFirst(prefix.count).components(separatedBy: "/")
		for route in allCases where route.policy.0 == head.method {
			let pattern = route.policy.1.components(separatedBy: "/")
			guard path.count == pattern.count else { continue }
			var id: UUID?
			if zip(path, pattern).allSatisfy({ part, expected in
				if expected == ":id" { id = UUID(uuidString: part); return id != nil }
				return expected == part
			}) { return (route, id) }
		}
		throw RemoteFailure(404)
	}
}

final class RemoteUpload {
	let clientID: UUID
	private weak var channel: Channel?
	let url: URL
	private let file: FileHandle
	private var count: UInt64 = 0
	private let capacity: () -> Int64?
	private let unit: UInt64
	private var transferred = false
	init(in directory: URL, length: UInt64, capacity: @escaping () -> Int64?, clientID: UUID, channel: Channel) throws {
		self.capacity = capacity
		unit = ArchiveImportPolicy.allocationUnit(at: directory)
		try ArchiveImportPolicy.remoteCLI.checkCompressed(length)
		try ArchiveImportPolicy.remoteCLI.requireSpace(ArchiveImportPolicy.allocatedBytes(length, nodes: 1, unit: unit), available: capacity())
		url = directory.appendingPathComponent("Remote-\(UUID().uuidString).ipa")
		self.clientID = clientID
		self.channel = channel
		try Data().write(to: url, options: .withoutOverwriting)
		do { file = try FileHandle(forWritingTo: url) }
		catch { try? FileManager.default.removeItem(at: url); throw error }
	}

	func append(_ buffer: ByteBuffer) throws {
		let size = UInt64(buffer.readableBytes)
		count += size
		try ArchiveImportPolicy.remoteCLI.checkCompressed(count)
		try ArchiveImportPolicy.remoteCLI.requireSpace(ArchiveImportPolicy.allocatedBytes(size, unit: unit), available: capacity())
		try file.write(contentsOf: Data(buffer.readableBytesView))
	}

	@MainActor func cancel() {
		channel?.close(promise: nil)
		if !transferred { try? FileManager.default.removeItem(at: url) }
	}

	@MainActor func submit(to library: RemoteControlLibrary) throws -> [String: Any] {
		guard count > 0 else { throw RemoteFailure(400) }
		try file.close()
		let result = try library.importPackage(file: url)
		transferred = true
		return result
	}

	deinit { if !transferred { try? FileManager.default.removeItem(at: url) } }
}

@MainActor final class RemoteControlServer {
	private weak var owner: RemoteControlCoordinator?
	private let uploadDirectory: URL
	private let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
	// Admission synchronizes a child loop with MainActor; listener shutdown must not wait on that loop.
	private let children = MultiThreadedEventLoopGroup(numberOfThreads: 1)
	private var channel: Channel?

	init(owner: RemoteControlCoordinator, uploadDirectory: URL) {
		self.owner = owner
		self.uploadDirectory = uploadDirectory
	}

	func start(port: Int) throws -> Int {
		do {
			channel = try ServerBootstrap(group: group, childGroup: children)
				.serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
				.childChannelOption(ChannelOptions.autoRead, value: false)
				.childChannelOption(ChannelOptions.maxMessagesPerRead, value: 1)
				.childChannelOption(ChannelOptions.recvAllocator, value: FixedSizeRecvByteBufferAllocator(capacity: 16 * 1024))
				.childChannelInitializer { channel in
					channel.pipeline.configureHTTPServerPipeline(withPipeliningAssistance: false).flatMap {
						channel.pipeline.addHandler(RemoteConnection(server: self))
					}
				}.bind(host: "127.0.0.1", port: port).wait()
			return channel!.localAddress!.port!
		} catch {
			children.shutdownGracefully { _ in }
			try group.syncShutdownGracefully()
			throw error
		}
	}

	func stop() {
		revokeUpload(clientID: nil)
		channel?.close(promise: nil)
		children.shutdownGracefully { _ in }
		try? group.syncShutdownGracefully()
		channel = nil
	}

	func revokeUpload(clientID: UUID?) {
		guard let library = owner?.library, let active = library.upload, clientID == nil || active.clientID == clientID else { return }
		library.upload = nil
		active.cancel()
	}

	private func authorize(_ head: HTTPRequestHead, peer: SocketAddress?) throws -> (RemoteControlCoordinator, RemoteRoute, UUID?, RemoteControlAuthStore.Client?) {
		guard let ip = peer?.ipAddress, ["127.0.0.1", "::1", "::ffff:127.0.0.1"].contains(ip) else { throw RemoteFailure(403) }
		guard let owner, owner.accepts(self), let port = owner.port else { throw RemoteFailure(503) }
		let hosts = head.headers["host"]
		guard head.headers["origin"].isEmpty, hosts.count == 1,
			  hosts[0].utf8.allSatisfy({ $0 < 128 }),
			  ["127.0.0.1", "[::1]", "localhost"].contains(where: { hosts[0].lowercased() == "\($0):\(port)" }) else { throw RemoteFailure(403) }
		let (route, id) = try RemoteRoute.match(head)
		guard let required = route.policy.2 else { return (owner, route, id, nil) }
		let authorization = head.headers["authorization"]
		guard authorization.count == 1, authorization[0].hasPrefix("Bearer "),
			  let client = try owner.auth.verify(token: String(authorization[0].dropFirst(7))) else { throw RemoteFailure(401) }
		guard client.scope == .admin || client.scope == required || (client.scope == .sign && required == .read) else { throw RemoteFailure(403) }
		return (owner, route, id, client)
	}

	fileprivate func admit(_ head: HTTPRequestHead, channel: Channel) throws -> RemoteUpload? {
		let (owner, route, _, client) = try authorize(head, peer: channel.remoteAddress)
		switch route {
		case .upload, .sign, .addSource, .deleteSource, .deleteApp, .install:
			try owner.library.requireIdle()
		default: break
		}
		switch route {
		case .request, .redeem, .sign, .addSource:
			let types = head.headers["content-type"]
			guard types.count == 1, types[0].components(separatedBy: ";")[0].trimmingCharacters(in: .whitespaces).lowercased() == "application/json" else { throw RemoteFailure(415) }
		default: break
		}
		if route == .upload {
			guard head.headers["content-type"] == ["application/octet-stream"] else { throw RemoteFailure(415) }
			let capacity = owner.availableBytes
			let file = try RemoteUpload(in: uploadDirectory, length: head.headers.first(name: "content-length").flatMap(UInt64.init) ?? 0,
										capacity: { [uploadDirectory] in capacity(uploadDirectory) }, clientID: client!.id, channel: channel)
			owner.library.upload = file
			return file
		}
		return nil
	}

	fileprivate func execute(_ head: HTTPRequestHead, peer: SocketAddress?, body: Data, file: RemoteUpload?) throws -> (Int, Data) {
		let (owner, route, id, client) = try authorize(head, peer: peer)
		func fields() throws -> [String: String] {
			if body.isEmpty { return [:] }
			guard let fields = try? JSONDecoder().decode([String: String].self, from: body) else { throw RemoteFailure(400) }
			return fields
		}
		let result: [String: Any]
		var status = 200
		switch route {
		case .request:
			let f = try fields()
			guard let name = f["clientName"], let scope = f["scope"].flatMap(RemoteScope.init(rawValue:)) else { throw RemoteFailure(400) }
			result = try owner.request(name: name, scope: scope)
		case .redeem:
			let f = try fields()
			guard let id = f["pairingId"].flatMap(UUID.init(uuidString:)), let secret = f["redemptionSecret"] else { throw RemoteFailure(403) }
			result = ["token": try owner.redeem(id: id, secret: secret)]
		case .status:
			result = ["status": "listening", "version": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "", "scope": client!.scope.rawValue]
		case .apps: result = ["apps": owner.library.apps()]
		case .sources: result = ["sources": owner.library.sources()]
		case .certificates: result = ["certificates": owner.library.certificates()]
		case .job: result = try owner.library.status(id: id!)
		case .sign: result = try owner.library.sign(id: id!, fields: fields()); status = 202
		case .upload:
			guard let file, owner.library.upload === file else { throw RemoteFailure(403) }
			owner.library.upload = nil
			result = try file.submit(to: owner.library); status = 202
		case .addSource:
			guard let value = try fields()["url"], let url = SourceURLPolicy.webURL(value), !SourceURLPolicy.unsafe(url) else { throw RemoteFailure(400) }
			result = try owner.library.addSource(url: url); status = 202
		case .deleteSource: try owner.library.deleteSource(id: id!); result = [:]
		case .deleteApp: try owner.library.deleteApp(id: id!); result = [:]
		case .install: try owner.library.install(id: id!); result = [:]; status = 202
		}
		if let client { owner.auth.touchLastUsed(clientID: client.id) }
		return (status, try JSONSerialization.data(withJSONObject: result))
	}
}

private final class RemoteConnection: ChannelInboundHandler {
	typealias InboundIn = HTTPServerRequestPart
	typealias OutboundOut = HTTPServerResponsePart
	private let server: RemoteControlServer
	private var head: HTTPRequestHead?
	private var body = Data()
	private var upload: RemoteUpload?
	private var closed = false
	private static let maxJSONBytes = 16 * 1024

	init(server: RemoteControlServer) { self.server = server }

	func channelActive(context: ChannelHandlerContext) { context.read() }

	func channelRead(context: ChannelHandlerContext, data: NIOAny) {
		guard !closed else { return }
		do {
			switch unwrapInboundIn(data) {
			case .head(let h):
				guard head == nil else { throw RemoteFailure(400) }
				head = h
				let channel = context.channel
				upload = try DispatchQueue.main.sync { try self.server.admit(h, channel: channel) }
			case .body(let buffer):
				if let upload { try upload.append(buffer) }
				else {
					guard body.count + buffer.readableBytes <= Self.maxJSONBytes else { throw RemoteFailure(413) }
					body.append(contentsOf: buffer.readableBytesView)
				}
			case .end:
				finish(context)
			}
		} catch { fail(error, context) }
	}

	func channelReadComplete(context: ChannelHandlerContext) {
		if !closed { context.read() }
	}

	private func finish(_ context: ChannelHandlerContext) {
		closed = true
		let peer = context.channel.remoteAddress
		let head = head!, body = body, upload = upload
		context.eventLoop.makeFutureWithTask {
			try await self.server.execute(head, peer: peer, body: body, file: upload)
		}.whenComplete { result in
			do { let (status, data) = try result.get(); self.reply(status, data, context) }
			catch { self.fail(error, context) }
		}
	}

	private func fail(_ error: Error, _ context: ChannelHandlerContext) {
		closed = true
		let status: Int
		switch error {
		case ArchiveAdmissionError.limit: status = 413
		case ArchiveAdmissionError.capacityUnavailable: status = 503
		case ArchiveAdmissionError.insufficientSpace: status = 507
		default: status = (error as? RemoteFailure)?.status ?? 500
		}
		reply(status, Data("{}".utf8), context)
	}

	private func reply(_ status: Int, _ data: Data, _ context: ChannelHandlerContext) {
		let channel = context.channel
		guard channel.isActive else { return }
		let headers = HTTPHeaders([("Content-Type", "application/json"), ("Cache-Control", "no-store"),
								   ("Content-Length", String(data.count)), ("Connection", "close")])
		context.write(wrapOutboundOut(.head(.init(version: .http1_1, status: .init(statusCode: status), headers: headers))), promise: nil)
		context.write(wrapOutboundOut(.body(.byteBuffer(ByteBuffer(bytes: data)))), promise: nil)
		context.writeAndFlush(wrapOutboundOut(.end(nil))).whenComplete { _ in channel.close(promise: nil) }
	}

	func errorCaught(context: ChannelHandlerContext, error: Error) { context.close(promise: nil) }
}
