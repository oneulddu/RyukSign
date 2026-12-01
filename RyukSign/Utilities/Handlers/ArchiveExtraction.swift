import Foundation
import ZIPFoundation

/// Archive writes are confined to caller-owned working directories.
enum ArchiveExtraction {
	struct MainAppCountError: LocalizedError {
		let count: Int
		var errorDescription: String? { "Expected exactly one main .app in Payload; found \(count)." }
	}
	static func validatePath(_ path: String) throws {
		_ = try Archive.memberComponents(path)
	}

	static func destination(for path: String, in directory: URL) throws -> URL {
		try validatePath(path)
		guard let destination = directory.resolvingContainedPath(path) else { throw CocoaError(.fileReadInvalidFileName) }
		return destination
	}

	static func retainedApp(in payload: URL) throws -> URL {
		let fm = FileManager.default
		guard try fm.attributesOfItem(atPath: payload.path)[.type] as? FileAttributeType == .typeDirectory else { throw CocoaError(.fileReadCorruptFile) }
		let apps = try fm.contentsOfDirectory(at: payload, includingPropertiesForKeys: nil)
			.filter { $0.pathExtension.lowercased() == "app" }
		guard apps.count == 1, let app = apps.first else {
			throw MainAppCountError(count: apps.count)
		}
		try Archive.validateRelocatableDirectory(app)
		return app
	}

	static func unzip(_ source: URL, to directory: URL, bufferSize: Int = 16 * 1024, useZlib: Bool = false, policy: ArchiveImportPolicy, limits: ArchiveMetadataLimits = .init(), availableCapacity: (() -> Int64?)? = nil, profile: ((String) -> Void)? = nil, checkpoint: (() throws -> Void)? = nil, progress: ((Double) -> Void)? = nil) throws {
		let started = ProcessInfo.processInfo.systemUptime
		var entries = 0
		var completed = false
		let decoder = useZlib ? "zlib" : "apple"
		defer {
			profile?("decoder=\(decoder) buffer=\(bufferSize) entries=\(entries) completed=\(completed) total=\(ProcessInfo.processInfo.systemUptime - started)")
		}
		try checkpoint?()
		let archive = try Archive(url: source, accessMode: .read)
		let tracker = Progress(totalUnitCount: 0)
		var lastReported = 0.0
		let observation = progress.map { report in
			tracker.observe(\.fractionCompleted, options: [.new]) { tracker, _ in
				let fraction = tracker.fractionCompleted
				if fraction >= lastReported + 0.01, fraction < 1 {
					lastReported = fraction
					report(fraction)
				}
			}
		}
		defer { observation?.invalidate() }
		try archive.extractAll(to: directory, bufferSize: bufferSize, useZlib: useZlib, progress: tracker,
			policy: policy, limits: limits, availableCapacity: availableCapacity, checkpoint: checkpoint, didPreflight: { progress?(0) }, didExtract: { entries += 1 })
		completed = true
		progress?(1)
	}
}
