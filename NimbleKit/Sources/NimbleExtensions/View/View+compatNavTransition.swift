//
//  View+NavTransition.swift
//  Luce
//
//  Created by samara on 30.01.2025.
//

import SwiftUI
import UIKit

extension View {
	@ViewBuilder
	public func compatNavigationTransition(id: String, ns: Namespace.ID) -> some View {
		if #available(iOS 18.0, *) {
			let _ = UIViewController.installZoomDismissGuard
			self.navigationTransition(.zoom(sourceID: id, in: ns))
		} else {
			self
		}
	}
	
	@ViewBuilder
	public func compatMatchedTransitionSource(id: String, ns: Namespace.ID) -> some View {
		if #available(iOS 18.0, *) {
			self.matchedTransitionSource(id: id, in: ns)
		} else {
			self
		}
	}
}

@available(iOS 18.0, *)
extension UIViewController {
	fileprivate static let installZoomDismissGuard: Void = {
		guard
			let original = class_getInstanceMethod(UIViewController.self, #selector(dismiss(animated:completion:))),
			let guarded = class_getInstanceMethod(UIViewController.self, #selector(_zoomGuardedDismiss(animated:completion:)))
		else { return }
		method_exchangeImplementations(original, guarded)
	}()

	// UIKit cannot morph a zoomed screen after its view has detached.
	@objc private dynamic func _zoomGuardedDismiss(animated: Bool, completion: (() -> Void)?) {
		let closing = presentedViewController ?? presentingViewController?.presentedViewController
		let isDetachedZoom = closing?.preferredTransition != nil && closing?.viewIfLoaded?.superview == nil
		_zoomGuardedDismiss(animated: animated && !isDetachedZoom, completion: completion)
	}
}
