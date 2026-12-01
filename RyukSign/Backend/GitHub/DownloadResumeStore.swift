import Foundation

struct DownloadResumeStore {
	let directory: URL
	let documents: URL

	init(caches: URL, documents: URL) {
		directory = caches.appendingPathComponent("ResumeData", isDirectory: true)
		self.documents = documents
	}

	func clean() throws {
		let fm = FileManager.default
		if fm.fileExists(atPath: directory.path) { try fm.removeItem(at: directory) }
		for file in try fm.contentsOfDirectory(at: documents, includingPropertiesForKeys: nil)
		where file.lastPathComponent.hasPrefix("ResumeData_") && file.pathExtension == "data" {
			try fm.removeItem(at: file)
		}
	}

	func remove(_ id: UUID) throws {
		let file = directory.appendingPathComponent(id.uuidString)
		if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
	}

	func load(_ id: UUID) -> Data? {
		try? Data(contentsOf: directory.appendingPathComponent(id.uuidString))
	}

	func save(_ data: Data?, id: UUID, freshOnResume: Bool) throws {
		try remove(id)
		guard !freshOnResume, let data, let safe = try sanitized(data) else { return }
		var dir = directory
		try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
		var values = URLResourceValues()
		values.isExcludedFromBackup = true
		try dir.setResourceValues(values)
		var file = dir.appendingPathComponent(id.uuidString)
		try safe.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
		do { try file.setResourceValues(values) }
		catch { try remove(id); throw error }
	}

	private func sanitized(_ data: Data) throws -> Data? {
		guard let plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return nil }
		if plist["$archiver"] != nil {
			let (root, object) = try decodeArchive(data, classes: [NSDictionary.self, NSString.self, NSNumber.self, NSData.self, NSArray.self])
			guard let dict = object as? [String: Any], let safe = try scrub(dict) else { return nil }
			return encodeArchive(safe, root: root)
		}
		guard let clean = try scrub(plist) else { return nil }
		return try PropertyListSerialization.data(fromPropertyList: clean, format: .binary, options: 0)
	}

	private func decodeArchive(_ data: Data, classes: [AnyClass]) throws -> (String, Any?) {
		let decoder = try NSKeyedUnarchiver(forReadingFrom: data)
		decoder.requiresSecureCoding = true
		defer { decoder.finishDecoding() }
		// CFNetwork uses this literal in addition to the standard key ("root").
		let root = decoder.containsValue(forKey: "NSKeyedArchiveRootObjectKey") ? "NSKeyedArchiveRootObjectKey" : NSKeyedArchiveRootObjectKey
		let value = decoder.decodeObject(of: classes, forKey: root)
		if let error = decoder.error { throw error }
		return (root, value)
	}

	private func encodeArchive(_ value: Any, root: String) -> Data {
		let encoder = NSKeyedArchiver(requiringSecureCoding: true)
		encoder.encode(value, forKey: root)
		encoder.finishEncoding()
		return encoder.encodedData
	}

	private func scrub(_ value: Any) throws -> Any? {
		switch value {
		case let dict as [String: Any]:
			var clean: [String: Any] = [:]
			for (key, item) in dict {
				if DownloadTransport.credentialHeaders.contains(key.lowercased()) { continue }
				if ["NSURLSessionResumeOriginalRequest","NSURLSessionResumeCurrentRequest"].contains(key) {
					guard let bytes = item as? Data else { return nil }
					let (root, object) = try decodeArchive(bytes, classes: [NSURLRequest.self])
					guard let archived = object as? NSURLRequest, let url = archived.url else { return nil }
					let request = archived as URLRequest
					guard !DownloadTransport.sensitive(request), request.httpMethod == "GET", request.httpBody == nil, request.httpBodyStream == nil,
						  try scrub(request.allHTTPHeaderFields ?? [:]) != nil else { return nil }
					var safe = URLRequest(url: url, cachePolicy: request.cachePolicy, timeoutInterval: request.timeoutInterval)
					safe.allHTTPHeaderFields = request.allHTTPHeaderFields
					clean[key] = encodeArchive(safe as NSURLRequest, root: root)
				} else if key == "NSURLSessionResumeResponse" {
					guard let bytes = item as? Data else { return nil }
					let (root, object) = try decodeArchive(bytes, classes: [HTTPURLResponse.self])
					guard let response = object as? HTTPURLResponse, let url = response.url, !DownloadTransport.sensitive(URLRequest(url: url)),
						  let headers = response.allHeaderFields as? [String: String], !headers.keys.contains(where: { $0.lowercased() == "set-cookie" }),
						  let cleanHeaders = try scrub(headers) as? [String: String],
						  let safe = HTTPURLResponse(url: url, statusCode: response.statusCode, httpVersion: nil, headerFields: cleanHeaders) else { return nil }
					clean[key] = encodeArchive(safe, root: root)
				} else {
					guard let safe = try scrub(item) else { return nil }
					clean[key] = safe
				}
			}
			return clean
		case let array as [Any]:
			var clean: [Any] = []
			for item in array {
				guard let safe = try scrub(item) else { return nil }
				clean.append(safe)
			}
			return clean
		case is Data: return nil
		case let string as String:
			if string.split(whereSeparator: \.isNewline).contains(where: { line in
				guard let colon = line.firstIndex(of: ":") else { return false }
				return DownloadTransport.credentialHeaders.contains(line[..<colon].trimmingCharacters(in: .whitespaces).lowercased())
			}) { return nil }
			if let url = URL(string: string), ["https","http"].contains(url.scheme?.lowercased()),
			   DownloadTransport.sensitive(URLRequest(url: url)) { return nil }
			return string
		default: return value
		}
	}
}
