//
//  CertificateReader.swift
//  RyukSign
//
//  Created by samara on 16.04.2025.
//

import Foundation

struct CertificateReader {
	let decoded: Certificate?

	init(_ file: URL?) {
		decoded = file.flatMap { Self.decode(Certificate.self, from: $0) }
	}

	static func decode<T: Decodable>(_ type: T.Type, from file: URL) -> T? {
		guard (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
			  let bytes = try? Data(contentsOf: file), let content = RSProvisionContent(bytes) else { return nil }
		return try? PropertyListDecoder().decode(type, from: content)
	}
}
