//
//  SourceFavorites.swift
//  RyukSign
//
//  Created by Ryuk
//

import Foundation
import Combine

final class SourceFavorites: ObservableObject {
	static let shared = SourceFavorites()

	@Published private(set) var identifiers: Set<String>

	private init() {
		identifiers = Set(UserDefaults.standard.stringArray(forKey: SourcePreferenceKey.favorites.rawValue) ?? [])
	}

	func contains(_ source: AltSource) -> Bool {
		source.identifier.map(identifiers.contains) ?? false
	}

	func toggle(_ source: AltSource) {
		guard let id = source.identifier else { return }
		if !identifiers.insert(id).inserted { identifiers.remove(id) }
		UserDefaults.standard.set(Array(identifiers), forKey: SourcePreferenceKey.favorites.rawValue)
	}
}
