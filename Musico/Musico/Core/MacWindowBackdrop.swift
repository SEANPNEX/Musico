#if targetEnvironment(macCatalyst)
import ObjectiveC.runtime
import SwiftUI
import UIKit

/// Updates the host UIWindow, Catalyst container hierarchy, and underlying NSWindow background
/// with a real behind-window frosted blur (`NSVisualEffectView`) without altering `alphaValue`,
/// keeping text, controls, and artwork 100% opaque while letting per-region opacity control translucency.
/// Also intercepts main-window close (`windowShouldClose:`) so closing hides the window (`orderOut:`)
/// instead of destroying the `UIWindowScene`, and re-shows it when the app becomes active
/// or when the Dock icon is clicked while already active (`applicationShouldHandleReopen:hasVisibleWindows:`).
struct MacWindowTransparencyApplier: UIViewRepresentable {
    let isTranslucent: Bool
    let hasCustomSidebarColor: Bool
    var refreshToken: AnyHashable = 0

    func makeUIView(context: Context) -> BackdropProbeView {
        let view = BackdropProbeView()
        view.isUserInteractionEnabled = false
        view.isOpaque = false
        view.backgroundColor = .clear
        view.isTranslucent = isTranslucent
        view.hasCustomSidebarColor = hasCustomSidebarColor
        return view
    }

    func updateUIView(_ uiView: BackdropProbeView, context: Context) {
        uiView.isTranslucent = isTranslucent
        uiView.hasCustomSidebarColor = hasCustomSidebarColor
        uiView.applyToHostWindow()
        DispatchQueue.main.async { [weak uiView] in
            uiView?.applyToHostWindow()
        }
    }

    final class BackdropProbeView: UIView {
        var isTranslucent = false
        var hasCustomSidebarColor = false

        private static let blurViewsByWindow = NSMapTable<NSObject, NSObject>.weakToWeakObjects()
        private static let closeProxiesByWindow = NSMapTable<NSObject, NSObject>.weakToStrongObjects()
        private static var becomeActiveObserver: NSObjectProtocol?
        private static var reopenDelegateProxy: AppReopenDelegateProxy?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            applyToHostWindow()
            DispatchQueue.main.async { [weak self] in
                self?.applyToHostWindow()
            }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            applyToHostWindow()
        }

        func applyToHostWindow() {
            guard let window else { return }
            let clearContainers = isTranslucent || hasCustomSidebarColor
            window.isOpaque = !isTranslucent
            window.backgroundColor = clearContainers ? Self.scrollHitTestableClearColor : nil
            if let rootVC = window.rootViewController {
                Self.applyContainerTransparency(to: rootVC, clear: clearContainers)
            }
            Self.applyNSWindowTransparency(isTranslucent: isTranslucent, hostUIWindow: window)
            Self.installCloseInterceptorIfNeeded(hostUIWindow: window)
            Self.ensureBecomeActiveObserverInstalled()
            Self.ensureDockReopenHandlerInstalled()
        }

        /// Imperceptible non-zero alpha (0.001 * 255 < 0.5, visually identical to `.clear`)
        /// that preserves Mac Catalyst scroll-wheel hit-testing on transparent view controllers
        /// and `UICollectionView` lists whose rows also use transparent backgrounds.
        static let scrollHitTestableClearColor = UIColor(white: 0.5, alpha: 0.001)

        private static func applyContainerTransparency(to vc: UIViewController, clear: Bool) {
            if clear {
                vc.view.isOpaque = false
                vc.view.backgroundColor = scrollHitTestableClearColor
                clearStructuralContainerViews(in: vc.view, depth: 0)
            } else if !TransparentNavigationContainerApplier.isMarkedTransparent(vc.view) {
                vc.view.isOpaque = true
            }
            for child in vc.children {
                applyContainerTransparency(to: child, clear: clear)
            }
        }

        private static func clearStructuralContainerViews(in view: UIView, depth: Int) {
            guard depth < 16 else { return }
            if view is UIControl || view is UILabel || view is UIImageView || view is UISlider || view is UISwitch
                || view is UICollectionViewCell || view is UITableViewCell {
                return
            }
            let typeName = String(describing: type(of: view))

            if view is UICollectionView || view is UITableView {
                view.isOpaque = false
                view.backgroundColor = scrollHitTestableClearColor
                return
            } else if typeName.contains("SplitView")
                        || typeName.contains("LayoutContainer")
                        || typeName.contains("Navigation")
                        || typeName.contains("TransitionView")
                        || typeName.contains("WrapperView")
                        || typeName.contains("Column")
                        || typeName.contains("Hosting")
                        || typeName.contains("Backdrop") {
                view.isOpaque = false
                if view.backgroundColor != nil {
                    view.backgroundColor = scrollHitTestableClearColor
                }
            }

            // Neutralize default navigation chrome UIVisualEffectView backdrops inside containers
            // while preserving the native sidebar material and SwiftUI's interactive glass effects.
            if let effectView = view as? UIVisualEffectView,
               typeName.contains("BarBackground") || typeName.contains("Navigation") {
                effectView.isHidden = true
            }

            for subview in view.subviews {
                clearStructuralContainerViews(in: subview, depth: depth + 1)
            }
        }

        private static func nsApplication() -> NSObject? {
            guard let appClass = NSClassFromString("NSApplication") as? AnyObject else { return nil }
            let sharedSel = NSSelectorFromString("sharedApplication")
            guard appClass.responds(to: sharedSel),
                  let nsApp = appClass.perform(sharedSel)?.takeUnretainedValue() as? NSObject else {
                return nil
            }
            return nsApp
        }

        private static func nsWindows() -> [NSObject] {
            guard let nsApp = nsApplication() else { return [] }
            let windowsSel = NSSelectorFromString("windows")
            guard nsApp.responds(to: windowsSel),
                  let windows = nsApp.perform(windowsSel)?.takeUnretainedValue() as? [NSObject] else {
                return []
            }
            return windows
        }

        private static func isMiniWindow(_ nsWindow: NSObject) -> Bool {
            let frameSel = NSSelectorFromString("frame")
            guard nsWindow.responds(to: frameSel),
                  let method = class_getInstanceMethod(type(of: nsWindow), frameSel) else {
                return false
            }
            typealias FrameIMP = @convention(c) (AnyObject, Selector) -> CGRect
            let imp = unsafeBitCast(method_getImplementation(method), to: FrameIMP.self)
            let rect = imp(nsWindow, frameSel)
            return rect.width <= 420 && rect.height <= 180
        }

        private static func isWindowVisible(_ nsWindow: NSObject) -> Bool {
            let visibleSel = NSSelectorFromString("isVisible")
            guard nsWindow.responds(to: visibleSel),
                  let method = class_getInstanceMethod(type(of: nsWindow), visibleSel) else {
                return false
            }
            typealias BoolIMP = @convention(c) (AnyObject, Selector) -> ObjCBool
            let imp = unsafeBitCast(method_getImplementation(method), to: BoolIMP.self)
            return imp(nsWindow, visibleSel).boolValue
        }

        private static func applyNSWindowTransparency(isTranslucent: Bool, hostUIWindow: UIWindow) {
            let allWindows = nsWindows()
            guard !allWindows.isEmpty else { return }

            guard let colorClass = NSClassFromString("NSColor") as? AnyObject else { return }
            let colorSel = NSSelectorFromString(isTranslucent ? "clearColor" : "windowBackgroundColor")
            guard colorClass.responds(to: colorSel),
                  let nsColor = colorClass.perform(colorSel)?.takeUnretainedValue() else {
                return
            }

            let matched = allWindows.filter { nsWindow in
                let uiWindowsSel = NSSelectorFromString("uiWindows")
                if nsWindow.responds(to: uiWindowsSel),
                   let uiWindows = nsWindow.perform(uiWindowsSel)?.takeUnretainedValue() as? [AnyObject] {
                    return uiWindows.contains { $0 === hostUIWindow }
                }
                return false
            }
            let targets = matched.isEmpty ? allWindows : matched

            let setOpaqueSel = NSSelectorFromString("setOpaque:")
            let setBgSel = NSSelectorFromString("setBackgroundColor:")
            let contentViewSel = NSSelectorFromString("contentView")

            for nsWindow in targets {
                if nsWindow.responds(to: setOpaqueSel),
                   let method = class_getInstanceMethod(type(of: nsWindow), setOpaqueSel) {
                    typealias SetOpaqueIMP = @convention(c) (AnyObject, Selector, ObjCBool) -> Void
                    let imp = unsafeBitCast(method_getImplementation(method), to: SetOpaqueIMP.self)
                    imp(nsWindow, setOpaqueSel, ObjCBool(!isTranslucent))
                }
                if nsWindow.responds(to: setBgSel) {
                    _ = nsWindow.perform(setBgSel, with: nsColor)
                }

                if nsWindow.responds(to: contentViewSel),
                   let contentView = nsWindow.perform(contentViewSel)?.takeUnretainedValue() as? NSObject {
                    updateBehindWindowBlur(on: nsWindow, contentView: contentView, enabled: isTranslucent)
                }
            }
        }

        private static func installCloseInterceptorIfNeeded(hostUIWindow: UIWindow) {
            let matched = nsWindows().filter { nsWindow in
                guard !isMiniWindow(nsWindow) else { return false }
                let uiWindowsSel = NSSelectorFromString("uiWindows")
                if nsWindow.responds(to: uiWindowsSel),
                   let uiWindows = nsWindow.perform(uiWindowsSel)?.takeUnretainedValue() as? [AnyObject] {
                    return uiWindows.contains { $0 === hostUIWindow }
                }
                return false
            }

            let delegateSel = NSSelectorFromString("delegate")
            let setDelegateSel = NSSelectorFromString("setDelegate:")

            for nsWindow in matched {
                if closeProxiesByWindow.object(forKey: nsWindow) != nil { continue }
                let existingDelegate = nsWindow.perform(delegateSel)?.takeUnretainedValue() as? NSObject
                if existingDelegate is CloseInterceptorProxy { continue }
                let proxy = CloseInterceptorProxy(targetWindow: nsWindow, forwardingDelegate: existingDelegate)
                closeProxiesByWindow.setObject(proxy, forKey: nsWindow)
                if nsWindow.responds(to: setDelegateSel) {
                    _ = nsWindow.perform(setDelegateSel, with: proxy)
                }
            }
        }

        private static func ensureBecomeActiveObserverInstalled() {
            guard becomeActiveObserver == nil else { return }
            becomeActiveObserver = NotificationCenter.default.addObserver(
                forName: NSNotification.Name("NSApplicationDidBecomeActiveNotification"),
                object: nil,
                queue: .main
            ) { _ in
                MainActor.assumeIsolated {
                    reopenHiddenMainWindowIfNeeded()
                }
            }
        }

        private static func ensureDockReopenHandlerInstalled() {
            guard reopenDelegateProxy == nil, let nsApp = nsApplication() else { return }
            let delegateSel = NSSelectorFromString("delegate")
            let setDelegateSel = NSSelectorFromString("setDelegate:")
            guard nsApp.responds(to: delegateSel), nsApp.responds(to: setDelegateSel) else { return }

            let existingDelegate = nsApp.perform(delegateSel)?.takeUnretainedValue() as? NSObject
            let proxy = AppReopenDelegateProxy(forwardingDelegate: existingDelegate) {
                reopenHiddenMainWindowIfNeeded()
            }
            reopenDelegateProxy = proxy
            _ = nsApp.perform(setDelegateSel, with: proxy)
        }

        private static func reopenHiddenMainWindowIfNeeded() {
            let trackedMainWindows = closeProxiesByWindow.keyEnumerator().allObjects
                .compactMap { $0 as? NSObject }
                .filter { !isMiniWindow($0) }
            let mainWindows = trackedMainWindows.isEmpty
                ? nsWindows().filter { !isMiniWindow($0) }
                : trackedMainWindows
            guard !mainWindows.isEmpty else { return }
            let hasVisibleMain = mainWindows.contains { isWindowVisible($0) }
            if !hasVisibleMain, let firstWindow = mainWindows.first {
                let orderFrontSel = NSSelectorFromString("makeKeyAndOrderFront:")
                if firstWindow.responds(to: orderFrontSel) {
                    _ = firstWindow.perform(orderFrontSel, with: nil)
                }
            }
        }

        private static func updateBehindWindowBlur(on nsWindow: NSObject, contentView: NSObject, enabled: Bool) {
            let existing = blurViewsByWindow.object(forKey: nsWindow)
            if !enabled {
                if let existing {
                    setBool(existing, selectorName: "setHidden:", value: true)
                }
                return
            }

            let blurView: NSObject
            if let existing {
                blurView = existing
            } else {
                guard let vevClass = NSClassFromString("NSVisualEffectView") as? NSObject.Type else { return }
                let created = vevClass.init()
                setAutoresizingMask(created, mask: 18) // NSViewWidthSizable | NSViewHeightSizable
                setInt(created, selectorName: "setBlendingMode:", value: 0) // NSVisualEffectBlendingModeBehindWindow
                setInt(created, selectorName: "setMaterial:", value: 6) // NSVisualEffectMaterialPopover
                setInt(created, selectorName: "setState:", value: 1) // NSVisualEffectStateActive
                blurView = created
                blurViewsByWindow.setObject(created, forKey: nsWindow)
            }

            if let bounds = getBounds(contentView) {
                setFrame(blurView, frame: bounds)
            }
            if !isDescendant(blurView, of: contentView) {
                addSubviewBelow(parent: contentView, child: blurView)
            }
            setBool(blurView, selectorName: "setHidden:", value: false)
        }

        private static func getBounds(_ view: AnyObject) -> CGRect? {
            let sel = NSSelectorFromString("bounds")
            guard view.responds(to: sel),
                  let method = class_getInstanceMethod(type(of: view), sel) else { return nil }
            typealias BoundsIMP = @convention(c) (AnyObject, Selector) -> CGRect
            let imp = unsafeBitCast(method_getImplementation(method), to: BoundsIMP.self)
            return imp(view, sel)
        }

        private static func setFrame(_ view: AnyObject, frame: CGRect) {
            let sel = NSSelectorFromString("setFrame:")
            guard view.responds(to: sel),
                  let method = class_getInstanceMethod(type(of: view), sel) else { return }
            typealias SetFrameIMP = @convention(c) (AnyObject, Selector, CGRect) -> Void
            let imp = unsafeBitCast(method_getImplementation(method), to: SetFrameIMP.self)
            imp(view, sel, frame)
        }

        private static func setAutoresizingMask(_ view: AnyObject, mask: UInt) {
            let sel = NSSelectorFromString("setAutoresizingMask:")
            guard view.responds(to: sel),
                  let method = class_getInstanceMethod(type(of: view), sel) else { return }
            typealias MaskIMP = @convention(c) (AnyObject, Selector, UInt) -> Void
            let imp = unsafeBitCast(method_getImplementation(method), to: MaskIMP.self)
            imp(view, sel, mask)
        }

        private static func setInt(_ target: AnyObject, selectorName: String, value: Int) {
            let sel = NSSelectorFromString(selectorName)
            guard target.responds(to: sel),
                  let method = class_getInstanceMethod(type(of: target), sel) else { return }
            typealias IntIMP = @convention(c) (AnyObject, Selector, Int) -> Void
            let imp = unsafeBitCast(method_getImplementation(method), to: IntIMP.self)
            imp(target, sel, value)
        }

        private static func setBool(_ target: AnyObject, selectorName: String, value: Bool) {
            let sel = NSSelectorFromString(selectorName)
            guard target.responds(to: sel),
                  let method = class_getInstanceMethod(type(of: target), sel) else { return }
            typealias BoolIMP = @convention(c) (AnyObject, Selector, ObjCBool) -> Void
            let imp = unsafeBitCast(method_getImplementation(method), to: BoolIMP.self)
            imp(target, sel, ObjCBool(value))
        }

        private static func isDescendant(_ child: AnyObject, of parent: AnyObject) -> Bool {
            let sel = NSSelectorFromString("isDescendantOf:")
            guard child.responds(to: sel),
                  let method = class_getInstanceMethod(type(of: child), sel) else { return false }
            typealias DescendantIMP = @convention(c) (AnyObject, Selector, AnyObject) -> ObjCBool
            let imp = unsafeBitCast(method_getImplementation(method), to: DescendantIMP.self)
            return imp(child, sel, parent).boolValue
        }

        private static func addSubviewBelow(parent: AnyObject, child: AnyObject) {
            let sel = NSSelectorFromString("addSubview:positioned:relativeTo:")
            guard parent.responds(to: sel),
                  let method = class_getInstanceMethod(type(of: parent), sel) else { return }
            typealias AddIMP = @convention(c) (AnyObject, Selector, AnyObject, Int, AnyObject?) -> Void
            let imp = unsafeBitCast(method_getImplementation(method), to: AddIMP.self)
            imp(parent, sel, child, -1, nil) // NSWindowBelow == -1
        }

        private final class AppReopenDelegateProxy: NSObject {
            private let forwardingDelegate: NSObject?
            private let onReopenWhenHidden: () -> Void

            init(forwardingDelegate: NSObject?, onReopenWhenHidden: @escaping () -> Void) {
                self.forwardingDelegate = forwardingDelegate
                self.onReopenWhenHidden = onReopenWhenHidden
                super.init()
            }

            @objc(applicationShouldHandleReopen:hasVisibleWindows:)
            func applicationShouldHandleReopen(_ sender: AnyObject, hasVisibleWindows flag: ObjCBool) -> Bool {
                if !flag.boolValue {
                    onReopenWhenHidden()
                }
                let sel = NSSelectorFromString("applicationShouldHandleReopen:hasVisibleWindows:")
                if let forwardingDelegate, forwardingDelegate.responds(to: sel),
                   let method = class_getInstanceMethod(type(of: forwardingDelegate), sel) {
                    typealias ReopenIMP = @convention(c) (AnyObject, Selector, AnyObject, ObjCBool) -> ObjCBool
                    let imp = unsafeBitCast(method_getImplementation(method), to: ReopenIMP.self)
                    return imp(forwardingDelegate, sel, sender, flag).boolValue
                }
                return true
            }

            override func responds(to aSelector: Selector!) -> Bool {
                if aSelector == NSSelectorFromString("applicationShouldHandleReopen:hasVisibleWindows:") {
                    return true
                }
                if let forwardingDelegate, forwardingDelegate.responds(to: aSelector) {
                    return true
                }
                return super.responds(to: aSelector)
            }

            override func forwardingTarget(for aSelector: Selector!) -> Any? {
                if let forwardingDelegate, forwardingDelegate.responds(to: aSelector) {
                    return forwardingDelegate
                }
                return super.forwardingTarget(for: aSelector)
            }
        }

        private final class CloseInterceptorProxy: NSObject {
            private weak var targetWindow: NSObject?
            private let forwardingDelegate: NSObject?

            init(targetWindow: NSObject, forwardingDelegate: NSObject?) {
                self.targetWindow = targetWindow
                self.forwardingDelegate = forwardingDelegate
                super.init()
            }

            @objc(windowShouldClose:)
            func windowShouldClose(_ sender: AnyObject) -> Bool {
                if let win = targetWindow ?? (sender as? NSObject) {
                    let orderOutSel = NSSelectorFromString("orderOut:")
                    if win.responds(to: orderOutSel) {
                        _ = win.perform(orderOutSel, with: nil)
                    }
                }
                return false
            }

            override func responds(to aSelector: Selector!) -> Bool {
                if aSelector == NSSelectorFromString("windowShouldClose:") {
                    return true
                }
                if let forwardingDelegate, forwardingDelegate.responds(to: aSelector) {
                    return true
                }
                return super.responds(to: aSelector)
            }

            override func forwardingTarget(for aSelector: Selector!) -> Any? {
                if let forwardingDelegate, forwardingDelegate.responds(to: aSelector) {
                    return forwardingDelegate
                }
                return super.forwardingTarget(for: aSelector)
            }
        }
    }
}
#endif
