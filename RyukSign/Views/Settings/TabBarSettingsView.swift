//
//  TabBarSettingsView.swift
//  RyukSign
//
//  Reorder, hide, and pick the default launch tab. Backed by TabBarPreferences,
//  which both tab bars read from.
//

import SwiftUI
import NimbleViews

// MARK: - View
struct TabBarSettingsView: View {
	@ObservedObject private var _prefs = TabBarPreferences.shared
	@State private var _isResetConfirmationPresented = false

	var body: some View {
		NBList(.localized("Tab Bar"), type: .list) {
			NBSection(.localized("Default Launch Tab")) {
				Picker(selection: $_prefs.defaultLaunch) {
					ForEach(_prefs.visibleTabs, id: \.self) { tab in
						Label(tab.title, systemImage: tab.icon).tag(tab)
					}
				} label: {
					Label(.localized("Open On Launch"), systemImage: "house")
				}
				.pickerStyle(.menu)
			} footer: {
				Text(.localized("Which tab the app opens to."))
			}

			NBSection(.localized("Tabs")) {
				ForEach(_prefs.orderedTabs, id: \.self) { tab in
					_row(for: tab)
				}
				.onMove { source, destination in
					_prefs.move(from: source, to: destination)
				}
			} footer: {
				Text(.localized("Hold a tab and drag to reorder. Settings can't be hidden."))
			}

			NBSection(.localized("Appearance")) {
				Toggle(isOn: $_prefs.usesFilledSymbols) {
					Label(.localized("Filled Icons"), systemImage: _prefs.usesFilledSymbols ? "square.fill.on.square.fill" : "square.on.square")
				}
			} footer: {
				Text(.localized("Show tab bar icons filled or as outlines."))
			}

			Section {
				Button(.localized("Reset to Defaults"), systemImage: "arrow.counterclockwise", role: .destructive) {
					_isResetConfirmationPresented = true
				}
				.disabled(_prefs.isDefault)
			} footer: {
				Text(.localized("Shows every tab in its original order, opens Library on launch and uses filled icons."))
			}
		}
		.confirmationDialog(
			.localized("Reset Tab Bar?"),
			isPresented: $_isResetConfirmationPresented,
			titleVisibility: .visible
		) {
			Button(.localized("Reset to Defaults"), role: .destructive) {
				withAnimation { _prefs.resetToDefaults() }
			}
			Button(.localized("Cancel"), role: .cancel) {}
		}
	}

	private func _row(for tab: TabEnum) -> some View {
		HStack(spacing: 12) {
			if _prefs.isHideable(tab) {
				Toggle(isOn: Binding(
					get: { !_prefs.isHidden(tab) },
					set: { _prefs.setHidden(tab, !$0) }
				)) {
					Label(tab.title, systemImage: tab.icon)
				}
			} else {
				Label(tab.title, systemImage: tab.icon)
				Spacer()
				Image(systemName: "lock")
					.font(.caption)
					.foregroundStyle(.secondary)
			}

			Image(systemName: "line.3.horizontal")
				.foregroundStyle(.tertiary)
				.accessibilityHidden(true)
		}
	}
}
