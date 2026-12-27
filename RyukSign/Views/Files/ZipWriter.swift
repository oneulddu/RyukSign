//
//  ZipWriter.swift
//  RyukSign
//
//  Created by Ryuk
//

import Foundation
import ZIPFoundation

enum ZipWriter {
	static func safeName(_ name: String) -> String {
		name.components(separatedBy: CharacterSet(charactersIn: "/\\:\0")).joined(separator: "_")
	}

	static func write(_ urls: [URL], to destination: URL, password: String? = nil, level: Int32 = -1,
					  progress: @escaping (Double) -> Void = { _ in }) throws {
		var names = Set<String>()
		var entries: [(path: String, url: URL)] = []
		for url in urls {
			let name = _unique(url, &names)
			entries.append((name, url))
			if try FileManager.default.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType == .typeDirectory {
				for path in try FileManager.default.subpathsOfDirectory(atPath: url.path) {
					entries.append((name + "/" + path, url.appendingPathComponent(path)))
				}
			}
		}
		let archive = try Archive(url: destination, accessMode: .create)
		do {
			let tracker = Progress(totalUnitCount: Int64(entries.count))
			let observation = tracker.observe(\.fractionCompleted, options: [.new]) { tracker, _ in
				progress(tracker.fractionCompleted)
			}
			defer { observation.invalidate() }
			for entry in entries {
				_ = try Archive.memberComponents(entry.path)
				let child = Progress(totalUnitCount: 1)
				tracker.addChild(child, withPendingUnitCount: 1)
				try archive.addEntry(with: entry.path, fileURL: entry.url,
									 compressionMethod: level == 0 ? .none : .deflate, compressionLevel: level,
									 progress: child, password: password)
			}
			progress(1)
		} catch {
			try? FileManager.default.removeItem(at: destination)
			throw error
		}
	}

	private static func _unique(_ url: URL, _ names: inout Set<String>) -> String {
		let base = safeName(url.lastPathComponent)
		var name = base
		var number = 2
		while !names.insert(name).inserted {
			let file = base as NSString
			name = "\(file.deletingPathExtension) (\(number))" + (file.pathExtension.isEmpty ? "" : ".\(file.pathExtension)")
			number += 1
		}
		return name
	}

}
