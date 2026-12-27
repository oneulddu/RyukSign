//
//  ArchiveEngine.swift
//  RyukSign
//
//  Created by Ryuk
//

import Foundation
import ZIPFoundation

enum ArchiveEngine {
	static func zip(directory: URL, to destination: URL, compression: ZipCompression, progress: ((Double) -> Void)?) throws {
		let method: CompressionMethod = compression == .NoCompression ? .none : .deflate

		var observation: NSKeyValueObservation?
		var reported: Progress?
		if let progress {
			let tracker = Progress(totalUnitCount: 1)
			observation = tracker.observe(\.fractionCompleted, options: [.new]) { tracker, _ in
				progress(tracker.fractionCompleted)
			}
			reported = tracker
		}
		defer { observation?.invalidate() }

		try FileManager.default.zipItem(
			at: directory,
			to: destination,
			shouldKeepParent: true,
			compressionMethod: method,
			compressionLevel: Int32(compression.rawValue),
			progress: reported
		)
	}
}
