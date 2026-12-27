//
//  ZipCompression+cases.swift
//  RyukSign
//
//  Created by samara on 22.04.2025.
//

enum ZipCompression: Int, CaseIterable {
	case NoCompression = 0
	case BestSpeed = 1
	case DefaultCompression = -1
	case BestCompression = 9
	
	var label: String {
		switch self {
		case .NoCompression: .localized("None")
		case .BestSpeed: .localized("Speed")
		case .DefaultCompression: .localized("Default")
		case .BestCompression: .localized("Best")
		}
	}
}
