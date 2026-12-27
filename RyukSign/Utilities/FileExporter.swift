//
//  FileExporter.swift
//  RyukSign
//
//  Created by Ryuk
//

import Foundation

enum FileExporter {
	/// Folders like `.framework` have to be zipped first
	static func shareableURL(for source: URL) -> URL? {
		let isDirectory = (try? source.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false
		guard isDirectory else { return source }

		let exportDir = FileManager.default.uniqueTemporaryDirectory("FileExport")
		let zipURL = exportDir.appendingPathComponent("\(source.lastPathComponent).zip")
		do {
			try FileManager.default.createDirectoryIfNeeded(at: exportDir)
			try ZipWriter.write([source], to: zipURL)
			return zipURL
		} catch {
			return nil
		}
	}
}
