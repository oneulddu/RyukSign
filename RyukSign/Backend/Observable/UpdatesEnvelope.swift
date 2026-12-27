import Foundation
import ImageIO
import UniformTypeIdentifiers
import zlib
import CryptoKit

struct UpdatesEnvelope: Codable {
	static let kind = "RyukSignUpdates"
	static let validity: TimeInterval = 24 * 60 * 60
	static let maxRows = 6
	static let maxBytes = 192 * 1024
	static let iconPixels = 64
	static let iconBytes = 16 * 1024
	struct Row: Codable {
		let name: String
		let version: String
		var png: Data? = nil
	}
	let version: Int
	let lastChecked: Date
	let rows: [Row]
	let count: Int

	static var file: URL? {
		FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: "group.ryuk2.anoxclan.com")?
			.appendingPathComponent("Updates", isDirectory: true).appendingPathComponent("selection.json")
	}

	struct Selection: Codable, Equatable {
		let version: Int, id: UUID, digest: Data
		func payload(at file: URL) -> URL { file.deletingLastPathComponent().appendingPathComponent(id.uuidString + ".json") }
	}
	static func selected(at file: URL?, now: Date) -> Self? {
		guard let file, let bytes = try? bytes(at:file, limit:512),
			  let selection = try? JSONDecoder().decode(Selection.self, from:bytes) else { return nil }
		return read(selection, at:file, now:now)
	}
	private static func bytes(at file: URL, limit: Int) throws -> Data? {
		let handle = try FileHandle(forReadingFrom:file)
		defer { try? handle.close() }
		guard let data = try handle.read(upToCount: limit + 1), data.count <= limit else { return nil }
		return data
	}
	static func read(_ selection: Selection, at file: URL, now: Date) -> Self? {
		try? bound(selection,at:file,now:now)
	}
	static func bound(_ selection: Selection, at file: URL, now: Date) throws -> Self? {
		do {
			guard selection.version == 1, let data = try bytes(at:selection.payload(at:file), limit:maxBytes),
				  Data(SHA256.hash(data:data)) == selection.digest else { return nil }
			return validated(data, now:now)
		} catch let e as CocoaError where e.code == .fileReadNoSuchFile { return nil }
	}
	static func validated(_ data: Data, now: Date) -> Self? {
		guard data.count <= maxBytes, let envelope = try? JSONDecoder().decode(Self.self, from: data),
			  envelope.version == 1, !(now < envelope.lastChecked), now.timeIntervalSince(envelope.lastChecked) < validity,
			  envelope.count >= 0, envelope.rows.count == min(envelope.count, maxRows),
			  envelope.rows.allSatisfy({ !$0.name.isEmpty && $0.name.utf8.count <= 400 && $0.version.utf8.count <= 192 && ($0.png.map(validIcon) ?? true) })
		else { return nil }
		return envelope
	}

	static func validIcon(_ data: Data) -> Bool {
		guard data.count <= iconBytes, intactChunks(data), let source = CGImageSourceCreateWithData(data as CFData, nil),
			  CGImageSourceGetType(source) as String? == UTType.png.identifier, CGImageSourceGetCount(source) == 1,
			  let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
			  let width = props[kCGImagePropertyPixelWidth] as? Int, let height = props[kCGImagePropertyPixelHeight] as? Int,
			  (1...iconPixels).contains(width), (1...iconPixels).contains(height),
			  CGImageSourceGetStatus(source) == .statusComplete else { return false }
		return CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary) != nil &&
			CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete
	}

	// ImageIO can recover pixels from truncated PNGs. Recovery is not a valid persisted envelope.
	private static func intactChunks(_ png: Data) -> Bool {
		png.withUnsafeBytes { bytes in
			guard bytes.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]) else { return false }
			func word(_ offset: Int) -> UInt32 { UInt32(bigEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self)) }
			var index = 8
			while bytes.count - index >= 12 {
				let size = Int(word(index))
				guard size <= bytes.count - index - 12 else { return false }
				let chunk = bytes.bindMemory(to: UInt8.self).baseAddress!.advanced(by: index + 4)
				guard UInt32(zlib.crc32(0, chunk, UInt32(size + 4))) == word(index + 8 + size) else { return false }
				if word(index + 4) == 0x49454e44 { return size == 0 && index + 12 == bytes.count }
				index += size + 12
			}
			return false
		}
	}
}
