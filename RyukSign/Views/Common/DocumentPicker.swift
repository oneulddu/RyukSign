//
//  DocumentPicker.swift
//  RyukSign
//
//  Created by Ryuk
//

import UIKit
import UniformTypeIdentifiers
import NimbleExtensions
import NimbleViews

/// In a SwiftUI `.sheet` the picker dismisses itself and later ones never show
enum DocumentPicker {
	@MainActor static func open(
		_ types: [UTType],
		multiple: Bool = false,
		folder: ImportFolder? = nil,
		onPick: @escaping ([URL]) -> Void
	) {
		#if targetEnvironment(macCatalyst)
		if #available(iOS 17.0, *) {
			guard let presenter = UIApplication.topViewController() else { return }
			FileImporterRepresentableView.present(from: presenter, allowedContentTypes: types, allowsMultipleSelection: multiple) { result in
				Task {
					do {
						let urls = try result.get()
						guard !urls.isEmpty else { return }
						let files = try await _copyImports(urls)
						await MainActor.run { onPick(files) }
					} catch {
						await MainActor.run { Toast.error(error.localizedDescription) }
					}
				}
			}
			return
		}
		#endif
		let picker = UIDocumentPickerViewController(forOpeningContentTypes: types, asCopy: true)
		picker.allowsMultipleSelection = multiple
		_present(picker, folder: folder) { urls in
			guard !urls.isEmpty else { return }
			onPick(urls)
		}
	}

	#if targetEnvironment(macCatalyst)
	private static func _copyImports(_ urls: [URL]) async throws -> [URL] {
		let fm = FileManager.default
		let root = fm.uniqueTemporaryDirectory("Picker")
		do {
			return try urls.enumerated().map { index, url in
				let scoped = url.startAccessingSecurityScopedResource()
				defer { if scoped { url.stopAccessingSecurityScopedResource() } }
				let directory = root.appendingPathComponent(String(index))
				try fm.createDirectory(at: directory, withIntermediateDirectories: true)
				let file = directory.appendingPathComponent(url.lastPathComponent)
				try fm.copyItem(at: url, to: file)
				return file
			}
		} catch {
			try? fm.removeItem(at: root)
			throw error
		}
	}
	#endif

	static func export(_ urls: [URL], onFinish: (() -> Void)? = nil) {
		guard !urls.isEmpty else { return }
		let picker = UIDocumentPickerViewController(forExporting: urls, asCopy: true)
		picker.directoryURL = UserDefaults.standard.bool(forKey: "RyukSign.useLastExportLocation")
			? nil
			: FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
		_present(picker, folder: nil) { _ in onFinish?() }
	}

	private static var _delegates: [ObjectIdentifier: Delegate] = [:]

	private static func _present(
		_ picker: UIDocumentPickerViewController,
		folder: ImportFolder?,
		onFinish: @escaping ([URL]) -> Void
	) {
		guard let presenter = UIApplication.topViewController() else { return }

		let key = ObjectIdentifier(picker)
		let delegate = Delegate(folder: folder) { urls in
			Presentation.afterDismiss {
				_delegates[key] = nil
				onFinish(urls)
			}
		}
		if let directory = delegate.startDirectory { picker.directoryURL = directory }
		picker.delegate = delegate
		_delegates[key] = delegate

		presenter.present(picker, animated: true)
	}

	private final class Delegate: NSObject, UIDocumentPickerDelegate {
		let startDirectory: URL?
		private let _finish: ([URL]) -> Void
		private var _scoped: URL?

		init(folder: ImportFolder?, finish: @escaping ([URL]) -> Void) {
			_finish = finish
			startDirectory = folder.flatMap(Self._bookmarked)
			super.init()
			// Scope must stay held while presented or directoryURL is ignored.
			if let url = startDirectory, url.startAccessingSecurityScopedResource() { _scoped = url }
		}

		func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
			_end(urls)
		}

		func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
			_end([])
		}

		private func _end(_ urls: [URL]) {
			_scoped?.stopAccessingSecurityScopedResource()
			_scoped = nil
			_finish(urls)
		}

		private static func _bookmarked(_ folder: ImportFolder) -> URL? {
			guard let data = UserDefaults.standard.data(forKey: folder.bookmarkKey) else { return nil }
			var stale = false
			return try? URL(resolvingBookmarkData: data, bookmarkDataIsStale: &stale)
		}
	}
}
