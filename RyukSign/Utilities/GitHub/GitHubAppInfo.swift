//
//  GitHubAppInfo.swift
//  RyukSign
//
//  Created by Ryuk
//

import Foundation
import AltSourceKit

/// GitHub only knows file names, so icons and identifiers come from the apps once they were imported
enum GitHubAppInfo {
	static let didLearn = Notification.Name("RyukSign.gitHubAppInfoChanged")

	private static let _identifiersKey = "RyukSign.publicGitHubAppIdentifiers"
	private static let _icons = RecordIcons(
		directory: URL.cachesDirectory.appendingPathComponent("PublicGitHubIcons", isDirectory: true),
		queue: DispatchQueue(label: "ryuksign.github-icons", qos: .utility)
	)
	private static let _observers = [RepositoryProvider.didChange, PremiumAuthority.didChange].map { name in
		NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in
			GitHubSource.sessionApps.removeAllObjects()
			NotificationCenter.default.post(name: didLearn, object: nil)
		}
	}

	static func migrateIfNeeded() {
		// Legacy entries lack provenance. Never consult them, even if removal must wait until the next launch.
		let legacyKey = "RyukSign.gitHubAppIdentifiers"
		if UserDefaults.standard.object(forKey: legacyKey) != nil {
			UserDefaults.standard.removeObject(forKey: legacyKey)
		}
		let legacyIcons = URL.applicationSupportDirectory.appendingPathComponent("GitHubIcons", isDirectory: true)
		do { try FileManager.default.removeItem(at: legacyIcons) }
		catch let error as CocoaError where error.code == .fileNoSuchFile {}
		catch { NSLog("Could not remove obsolete GitHub icons") }
	}

	private static func _key(_ id: String) -> String {
		var path = id.split(separator: "/")
		if GitHubSource.isNightly(id) { path.remove(at: 3) }
		let id = path.joined(separator: "/")
		return id.sha256() ?? id
	}

	@MainActor
	static func learn(from app: AppInfoPresentable, download: Download) {
		guard let id = download.origin?.appID, id.hasPrefix("github.com/"),
			  download.repositoryGeneration == RepositoryProvider.generation else { return }
		let key = _key(id)
		let identifier = app.originalIdentifier ?? app.identifier
		guard download.acquisition?.completed(with: download.completedAssetPath) != nil else {
			_ = _observers
			GitHubSource.sessionApps.setObject(.init(identifier: identifier, uuid: app.uuid), forKey: key as NSString)
			SourcesViewModel.shared.refreshGitHubIcons()
			NotificationCenter.default.post(name: didLearn, object: nil)
			return
		}

		GitHubSource.sessionApps.removeObject(forKey: key as NSString)
		guard let bundle = Storage.shared.getAppDirectory(for: app) else { return }
		var identifiers = UserDefaults.standard.dictionary(forKey: _identifiersKey) ?? [:]
		identifiers[key] = identifier
		UserDefaults.standard.set(identifiers, forKey: _identifiersKey)

		_icons.save(from: bundle, for: key) {
			SourcesViewModel.shared.refreshGitHubIcons()
			NotificationCenter.default.post(name: didLearn, object: nil)
		}
	}

	static func identifier(for id: String) -> String? {
		let key = _key(id)
		if let learned = GitHubSource.sessionApps.object(forKey: key as NSString) { return learned.identifier }
		return UserDefaults.standard.dictionary(forKey: _identifiersKey)?[key] as? String
	}

	@MainActor static func sessionApp(for id: String?) -> AppInfoPresentable? {
		guard let id, id.hasPrefix("github.com/"),
			  let uuid = GitHubSource.sessionApps.object(forKey: _key(id) as NSString)?.uuid else { return nil }
		return Storage.shared.app(withUuid: uuid)
	}

	static func reset() {
		GitHubSource.sessionApps.removeAllObjects()
		UserDefaults.standard.removeObject(forKey: _identifiersKey)
		_icons.removeAll()
		NotificationCenter.default.post(name: didLearn, object: nil)
	}

	static func icon(for id: String) -> URL? {
		let icon = _icons.url(for: _key(id))
		return FileManager.default.fileExists(atPath: icon.path) ? icon : nil
	}

	static func applyIcons(to repository: ASRepository) -> ASRepository {
		guard GitHubSource(repository) != nil else { return repository }
		var repository = repository
		for index in repository.apps.indices {
			if let icon = repository.apps[index].id.flatMap(icon) { repository.apps[index].iconURL = icon }
		}
		return repository
	}
}
