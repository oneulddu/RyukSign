//
//  AppStoreHelper.swift
//  RyukSign
//
//  Created by Ryuk on 11.10.2025.
//

import Foundation
#if canImport(UIKit)
import UIKit
import NimbleExtensions
#endif

enum AppStoreHelper {
	static func link(trackId: Int64, country: String) -> URL? {
		guard trackId > 0 else { return nil }
		return URL(string: "https://apps.apple.com/\(AppStoreCatalogService.storefront(country))/app/id\(trackId)")
	}

	static func lookupLink(_ apps: [CatalogApp], bundleId: String, country: String) -> URL? {
		guard !bundleId.isEmpty,
		      let app = apps.first(where: { $0.bundleId == bundleId && $0.trackId > 0 }) else { return nil }
		return link(trackId: app.trackId, country: country)
	}

	#if canImport(UIKit)
	@MainActor static func openAppStore(for bundleId: String) {
		Task {
			let country = AppStoreCatalogService.storefront()
			let message: String
			do {
				let apps = try await AppStoreCatalogService.apps(.lookup(bundleId), country: country)
				if let url = lookupLink(apps, bundleId: bundleId, country: country) {
					Presentation.afterDismiss {
						UIApplication.shared.open(url, options: [:]) { opened in
							if !opened { showError(.localized("Failed to open App Store")) }
						}
					}
					return
				}
				message = .localized("App not found on App Store")
			} catch {
				message = .localized("App Store lookup failed")
			}
			Presentation.afterDismiss { showError(message) }
		}
	}

	@MainActor private static func showError(_ message: String) {
		guard let presenter = UIApplication.topViewController() else { return }
		UIAlertController.showAlert(presenter, title: .localized("App Store"), message: message,
		                            actions: [UIAlertAction(title: .localized("OK"), style: .default)])
	}
	#endif
}
