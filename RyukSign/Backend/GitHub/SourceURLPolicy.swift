import Foundation
import Darwin

enum SourcePreferenceKey: String {
	case favorites = "RyukSign.favoriteSources"
	case exclusions = "RyukSign.excludedSourceIdentifiers"
	case updatePins = "RyukSign.updatePins"
	case gitHubRepositories = "RyukSign.githubRepositories"
}

enum SourceURLPolicy {
	static let credentialParameters: Set<String> = ["private_token", "access_token", "token"]

	private static func normalizeHost(in parts: inout URLComponents) -> Bool {
		guard let host = parts.host, !host.isEmpty, let encoded = parts.percentEncodedHost,
			  host.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters).union(CharacterSet(charactersIn: "/\\?#@"))) == nil else { return false }
		if encoded.first == "[" {
			guard encoded.last == "]" else { return false }
			var literal = encoded.dropFirst().dropLast()
			var zone: String?
			if let delimiter = literal.firstIndex(of: "%") {
				let scope = literal[delimiter...]
				let separator = "%25"
				guard scope.hasPrefix(separator) else { return false }
				let name = scope.dropFirst(separator.count)
				let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
				guard !name.isEmpty, name.rangeOfCharacter(from: allowed.inverted) == nil else { return false }
				zone = name.lowercased()
				literal = literal[..<delimiter]
			}
			var address = in6_addr()
			guard inet_pton(AF_INET6, String(literal), &address) == 1 else { return false }
			var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
			guard inet_ntop(AF_INET6, &address, &buffer, socklen_t(INET6_ADDRSTRLEN)) != nil else { return false }
			let ip = String(cString: buffer).lowercased()
			parts.host = "[\(ip)\(zone.map { "%" + $0 } ?? "")]"
			// Foundation can interpret a decoded scope beginning with "25" as the escaped delimiter.
			return parts.percentEncodedHost == "[\(ip)\(zone.map { "%25" + $0 } ?? "")]"
		}
		guard host.rangeOfCharacter(from: CharacterSet(charactersIn: "[]:%")) == nil else { return false }
		parts.host = host.lowercased()
		return true
	}

	static func endpointComponents(_ url: URL) -> URLComponents? {
		guard validAuthority(url.absoluteURL.absoluteString), var parts = URLComponents(url: url, resolvingAgainstBaseURL: true),
			  let scheme = parts.scheme?.lowercased(), normalizeHost(in: &parts) else { return nil }
		parts.scheme = scheme
		if (scheme == "https" && parts.port == 443) || (scheme == "http" && parts.port == 80) { parts.port = nil }
		parts.fragment = nil
		return parts
	}

	private static func validAuthority(_ text: String) -> Bool {
		guard let start = text.range(of:"://") else { return false }
		let authority = text[start.upperBound...].prefix { !"/?#".contains($0) }
		let hostPort = authority.split(separator:"@",omittingEmptySubsequences:false).last ?? ""
		let suffix: Substring
		if hostPort.first == "[" {
			guard let end = hostPort.firstIndex(of:"]") else { return false }
			suffix = hostPort[hostPort.index(after:end)...]
		} else { suffix = hostPort.drop { $0 != ":" } }
		if suffix.isEmpty { return true }
		let digits = suffix.dropFirst()
		return suffix.first == ":" && !digits.isEmpty && digits.utf8.allSatisfy { (48...57).contains($0) } &&
			UInt16(digits).map { $0 > 0 } == true
	}

	static func denialComponents(_ url: URL) -> URLComponents? {
		guard var parts = endpointComponents(url), var host = parts.host else { return nil }
		if host.hasSuffix(".") { host.removeLast() }
		guard !host.isEmpty else { return nil }
		parts.host = host
		let bytes = Array(parts.percentEncodedPath.utf8)
		var i = 0, decoded = [UInt8]()
		while i < bytes.count {
			if bytes[i] == 37, i + 2 < bytes.count, let octet = UInt8(String(decoding:bytes[i+1...i+2],as:UTF8.self),radix:16) {
				if (65...90).contains(octet) || (97...122).contains(octet) || (48...57).contains(octet) || [45,46,95,126].contains(octet) {
					decoded.append(octet)
				} else { decoded.append(contentsOf:String(format:"%%%02X",octet).utf8) }
				i += 3
			} else { decoded.append(bytes[i]); i += 1 }
		}
		parts.percentEncodedPath = decoded.isEmpty ? "/" : removeDotSegments(String(decoding:decoded,as:UTF8.self))
		return parts
	}
	private static func removeDotSegments(_ path: String) -> String {
		var input = path[...], output = [Substring]()
		while !input.isEmpty {
			if input.hasPrefix("../") { input = input.dropFirst(3) }
			else if input.hasPrefix("./") { input = input.dropFirst(2) }
			else if input.hasPrefix("/./") || input == "/." { input = input == "/." ? "/" : input.dropFirst(2) }
			else if input.hasPrefix("/../") || input == "/.." {
				input = input == "/.." ? "/" : input.dropFirst(3)
				_ = output.popLast()
			} else if input == "." || input == ".." { break }
			else {
				let segment = input.first == "/" ? input.dropFirst() : input
				let end = segment.firstIndex(of:"/") ?? input.endIndex
				output.append(input[..<end])
				input = input[end...]
			}
		}
		return output.joined()
	}
	static func denialOrigin(_ url: URL) -> String? {
		guard let p = denialComponents(url), let host = p.host, let scheme = p.scheme,
			  let port = p.port ?? (scheme == "https" ? 443 : scheme == "http" ? 80 : nil) else { return nil }
		return "\(scheme)://\(host):\(port)"
	}

	static func endpointKey(_ url: URL) -> String {
		endpointComponents(url)?.string ?? url.absoluteString
	}

	// Backup denial also covers reordered query aliases; never use it to establish catalog identity.
	static func withheldEndpointKey(_ url: URL) -> String {
		guard var parts = denialComponents(url) else { return url.absoluteString }
		parts.queryItems = parts.queryItems?.sorted { $0.name < $1.name }
		return parts.string ?? url.absoluteString
	}

	static func webURL(_ string: String) -> URL? {
		guard validAuthority(string), string.rangeOfCharacter(from:.whitespacesAndNewlines.union(.controlCharacters)) == nil,
			  var parts = URLComponents(string: string), ["http", "https"].contains(parts.scheme?.lowercased()),
			  let url = parts.url, normalizeHost(in: &parts),
			  parts.port.map({ (1...65535).contains($0) }) ?? true else { return nil }
		return url
	}

	static func unsafe(_ url: URL) -> Bool {
		let parts = URLComponents(url: url, resolvingAgainstBaseURL: false)
		if url.user != nil || url.password != nil || parts?.queryItems?.contains(where: {
			credentialParameters.contains($0.name.lowercased())
		}) == true { return true }
		return parts?.fragment?.split(whereSeparator: { "&;?".contains($0) }).contains { field in
			credentialParameters.contains(field.prefix { $0 != "=" }.lowercased())
		} == true
	}

	static func unsafeIdentity(_ string: String) -> Bool {
		guard let url = URL(string: string) else { return string.contains("://") }
		if url.host != nil || string.contains("://") || ["http", "https"].contains(url.scheme?.lowercased()) {
			guard webURL(string) != nil else { return true }
		}
		return unsafe(url)
	}

	static func exportable(_ url: URL?, identifier: String?) -> URL? {
		guard let url, webURL(url.absoluteString) != nil, !unsafe(url), !unsafeIdentity(identifier ?? "") else { return nil }
		return url
	}
}
