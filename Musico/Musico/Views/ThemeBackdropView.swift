import ObjectiveC.runtime
import SwiftUI
import UIKit
import CoreImage
import CoreImage.CIFilterBuiltins

/// Pre-processes and caches blurred/saturated backdrop images off the main thread so transparent
/// scrolling lists never trigger live per-frame CoreAnimation Gaussian blur re-renders.
final class BackdropBlurCache: @unchecked Sendable {
    static let shared = BackdropBlurCache()

    private let cache: NSCache<NSString, UIImage> = {
        let store = NSCache<NSString, UIImage>()
        store.countLimit = 24
        return store
    }()
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])

    static func quantizedBlurKey(_ radius: Double) -> Int {
        guard radius.isFinite, radius > 0 else { return 0 }
        return Int((min(radius, 64) * 2).rounded())
    }

    func processedImage(
        from source: UIImage,
        cacheKey: String,
        blurRadius: Double,
        saturation: Double = 1.0,
        maxDimension: CGFloat = 1440
    ) -> UIImage {
        let clampedBlur = (blurRadius.isFinite && blurRadius > 0) ? min(blurRadius, 64) : 0
        let needsBlur = clampedBlur > 0.01
        let needsSaturation = saturation.isFinite && abs(saturation - 1.0) > 0.01
        guard needsBlur || needsSaturation else { return source }

        let satKey = Int((saturation * 100).rounded())
        let fullKey = "\(cacheKey)|b=\(Self.quantizedBlurKey(clampedBlur))|s=\(satKey)|m=\(Int(maxDimension))" as NSString
        if let cached = cache.object(forKey: fullKey) {
            return cached
        }

        let working = downscaledIfNeeded(source, maxDimension: maxDimension)
        guard var ciImage = CIImage(image: working) else {
            return working
        }
        let baseExtent = ciImage.extent

        if needsSaturation {
            let colorControls = CIFilter.colorControls()
            colorControls.inputImage = ciImage
            colorControls.saturation = Float(saturation)
            if let adjusted = colorControls.outputImage {
                ciImage = adjusted
            }
        }

        if needsBlur {
            let scaleFactor = max(0.5, min(2.0, Double(working.size.width) / 720.0))
            let blurFilter = CIFilter.gaussianBlur()
            blurFilter.inputImage = ciImage.clampedToExtent()
            blurFilter.radius = Float(clampedBlur * scaleFactor)
            if let blurred = blurFilter.outputImage?.cropped(to: baseExtent) {
                ciImage = blurred
            }
        }

        guard let cgImage = ciContext.createCGImage(ciImage, from: baseExtent) else {
            return working
        }
        let rendered = UIImage(cgImage: cgImage, scale: 1, orientation: .up)
        cache.setObject(rendered, forKey: fullKey)
        return rendered
    }

    private func downscaledIfNeeded(_ image: UIImage, maxDimension: CGFloat) -> UIImage {
        let pixelW = image.size.width * image.scale
        let pixelH = image.size.height * image.scale
        let longest = max(pixelW, pixelH)
        guard longest > maxDimension, longest > 0 else { return image }
        let ratio = maxDimension / longest
        let targetSize = CGSize(width: max(1, (pixelW * ratio).rounded()), height: max(1, (pixelH * ratio).rounded()))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        return UIGraphicsImageRenderer(size: targetSize, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: targetSize))
        }
    }
}

/// Renders per-region theme backdrops:
/// - `mainContent`: full-bleed color and optional blurred background image scaled together by window opacity.
/// - `sidebar`: solid sidebar background color (never renders background images or window transparency).
/// - `playerBar`: clean player bar base color + window opacity (never renders background images).
struct ThemeBackdropView: View {
    enum Role {
        case mainContent
        case sidebar
        case playerBar
    }

    var role: Role = .mainContent

    @Environment(\.themeManager) private var themeManager
    @Environment(\.colorScheme) private var colorScheme
    @State private var loadedImage: UIImage?

    private struct BackdropLoadKey: Equatable {
        let url: URL?
        let quantizedBlur: Int
    }

    var body: some View {
        switch role {
        case .mainContent:
            let blurRadius = themeManager.settings.backgroundImageBlur
            let loadKey = BackdropLoadKey(
                url: themeManager.backgroundImageURL,
                quantizedBlur: BackdropBlurCache.quantizedBlurKey(blurRadius)
            )
            mainContentBackdrop
                .ignoresSafeArea()
                .allowsHitTesting(false)
                .accessibilityHidden(true)
                .task(id: loadKey) {
                    guard let imageURL = loadKey.url else {
                        loadedImage = nil
                        return
                    }
                    let image = await Task.detached(priority: .userInitiated) { () -> UIImage? in
                        guard let raw = UIImage(contentsOfFile: imageURL.path) else { return nil }
                        let attrs = try? FileManager.default.attributesOfItem(atPath: imageURL.path)
                        let mtime = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
                        return BackdropBlurCache.shared.processedImage(
                            from: raw,
                            cacheKey: "theme:\(imageURL.path):\(Int(mtime))",
                            blurRadius: blurRadius,
                            maxDimension: 1440
                        )
                    }.value
                    if !Task.isCancelled {
                        loadedImage = image
                    }
                }
        case .sidebar:
            sidebarBackdrop
                .ignoresSafeArea()
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        case .playerBar:
            playerBarBackdrop
                .ignoresSafeArea()
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    @ViewBuilder
    private var mainContentBackdrop: some View {
        let baseColor = themeManager.activeBackgroundColor ?? Color(.systemBackground)
        let windowOpacity = themeManager.effectiveBackgroundOpacity
        let imageOpacity = themeManager.settings.backgroundImageOpacity

        if let loadedImage {
            let content = ZStack {
                baseColor
                GeometryReader { proxy in
                    Image(uiImage: loadedImage)
                        .resizable()
                        .scaledToFill()
                        .frame(width: proxy.size.width, height: proxy.size.height)
                        .clipped()
                        .opacity(imageOpacity)
                }
            }
            if windowOpacity < 0.999 {
                content
                    .compositingGroup()
                    .opacity(windowOpacity)
            } else {
                content
            }
        } else if let customColor = themeManager.activeBackgroundColor {
            customColor.opacity(windowOpacity)
        } else if themeManager.isWindowTranslucent {
            defaultMainBaseColor.opacity(windowOpacity)
        } else {
            Color.clear
        }
    }

    @ViewBuilder
    private var sidebarBackdrop: some View {
        if let sidebarColor = themeManager.activeSidebarBackgroundColor {
            sidebarColor
        } else if let mainColor = themeManager.activeBackgroundColor {
            mainColor
        } else {
            Color.clear
        }
    }

    @ViewBuilder
    private var playerBarBackdrop: some View {
        if themeManager.isWindowTranslucent || themeManager.activeBackgroundColor != nil {
            let base = themeManager.activeBackgroundColor ?? defaultPlayerBarBaseColor
            base.opacity(themeManager.effectiveBackgroundOpacity)
        } else {
            Color.clear
        }
    }

    private var defaultMainBaseColor: Color {
        let scheme = themeManager.preferredColorScheme ?? colorScheme
        return scheme == .dark ? Color(red: 0.09, green: 0.09, blue: 0.10) : Color.white
    }

    private var defaultPlayerBarBaseColor: Color {
        let scheme = themeManager.preferredColorScheme ?? colorScheme
        return scheme == .dark ? Color(red: 0.12, green: 0.12, blue: 0.13) : Color(red: 0.98, green: 0.98, blue: 0.98)
    }
}

/// Applies the theme accent tint, preferred color scheme, and adaptive/custom foreground styles.
struct ThemeStylingModifier: ViewModifier {
    let themeManager: ThemeManager

    func body(content: Content) -> some View {
        let tinted = content
            .environment(\.themeManager, themeManager)
            .tint(themeManager.accentColor)
            .preferredColorScheme(themeManager.preferredColorScheme)

        if let fg = themeManager.primaryForegroundColor {
            tinted.foregroundStyle(fg, fg.opacity(0.68))
        } else {
            tinted
        }
    }
}

extension View {
    func applyTheme(_ themeManager: ThemeManager) -> some View {
        modifier(ThemeStylingModifier(themeManager: themeManager))
    }

    @ViewBuilder
    func hiddenScrollBackgroundIfThemed(_ themeManager: ThemeManager) -> some View {
        if themeManager.hasCustomBackdrop {
            scrollContentBackground(.hidden)
        } else {
            self
        }
    }

    func prominentAccentButtonStyle() -> some View {
        modifier(ProminentAccentButtonModifier())
    }
}

/// Ensures `.borderedProminent` buttons always use the active theme accent fill and
/// luminance-aware foreground contrast even inside `ThemeStylingModifier` trees.
struct ProminentAccentButtonModifier: ViewModifier {
    @Environment(\.themeManager) private var themeManager

    func body(content: Content) -> some View {
        content
            .buttonStyle(.borderedProminent)
            .tint(themeManager.accentColor)
            .foregroundStyle(themeManager.prominentAccentForegroundColor)
    }
}

/// Clears UIKit's default opaque `.systemBackground` on the enclosing `UINavigationController`
/// and hosting container hierarchy whenever a SwiftUI `NavigationStack` is rendered over a custom
/// or ambient player backdrop. Preserves scroll-wheel hit-testing on Mac Catalyst via an
/// imperceptible non-zero alpha clear color and never traverses above the enclosing navigation stack.
struct TransparentNavigationContainerApplier: UIViewRepresentable {
    let isEnabled: Bool
    let refreshTrigger: AnyHashable

    @MainActor private static var transparentMarkerKey: UInt8 = 0

    @MainActor
    static func markTransparent(_ view: UIView) {
        objc_setAssociatedObject(view, &transparentMarkerKey, true, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }

    @MainActor
    static func isMarkedTransparent(_ view: UIView) -> Bool {
        (objc_getAssociatedObject(view, &transparentMarkerKey) as? Bool) == true
    }

    static var clearFillColor: UIColor {
        #if targetEnvironment(macCatalyst)
        UIColor(white: 0.5, alpha: 0.001)
        #else
        .clear
        #endif
    }

    struct AppliedState: Equatable {
        let isEnabled: Bool
        let refreshTrigger: AnyHashable
        let interfaceStyle: UIUserInterfaceStyle
        let windowID: ObjectIdentifier?
    }

    func makeUIView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.configure(isEnabled: isEnabled, refreshTrigger: refreshTrigger)
        return view
    }

    func updateUIView(_ uiView: ProbeView, context: Context) {
        uiView.configure(isEnabled: isEnabled, refreshTrigger: refreshTrigger)
    }

    static func dismantleUIView(_ uiView: ProbeView, coordinator: ()) {
        uiView.cancelPendingApplies()
    }

    final class ProbeView: UIView {
        var isEnabled = false
        var refreshTrigger: AnyHashable = AnyHashable(0)
        private(set) var lastAppliedState: AppliedState?
        private(set) var hierarchyWalkCount = 0

        private var pendingAsyncWorkItem: DispatchWorkItem?
        private var pendingDelayedWorkItem: DispatchWorkItem?

        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
            isOpaque = false
            backgroundColor = .clear
            registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: ProbeView, _) in
                self.scheduleApplyIfStateChanged()
            }
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        private var currentState: AppliedState {
            AppliedState(
                isEnabled: isEnabled,
                refreshTrigger: refreshTrigger,
                interfaceStyle: traitCollection.userInterfaceStyle,
                windowID: window.map(ObjectIdentifier.init)
            )
        }

        func configure(isEnabled: Bool, refreshTrigger: AnyHashable) {
            self.isEnabled = isEnabled
            self.refreshTrigger = refreshTrigger
            if !isEnabled {
                cancelPendingApplies()
                lastAppliedState = nil
                return
            }
            scheduleApplyIfStateChanged()
        }

        func cancelPendingApplies() {
            pendingAsyncWorkItem?.cancel()
            pendingAsyncWorkItem = nil
            pendingDelayedWorkItem?.cancel()
            pendingDelayedWorkItem = nil
        }

        override func didMoveToSuperview() {
            super.didMoveToSuperview()
            if superview == nil {
                cancelPendingApplies()
                lastAppliedState = nil
            } else {
                scheduleApplyIfStateChanged()
            }
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window == nil {
                cancelPendingApplies()
                lastAppliedState = nil
            } else {
                scheduleApplyIfStateChanged()
            }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            guard isEnabled, window != nil else { return }
            if currentState != lastAppliedState {
                applyNow()
            }
        }

        func scheduleApplyIfStateChanged() {
            guard isEnabled, window != nil else { return }
            guard currentState != lastAppliedState else { return }
            scheduleApply()
        }

        func scheduleApply() {
            cancelPendingApplies()
            guard isEnabled, window != nil else { return }
            applyNow()

            let asyncItem = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.pendingAsyncWorkItem = nil
                self.applyNow()
            }
            pendingAsyncWorkItem = asyncItem
            DispatchQueue.main.async(execute: asyncItem)

            let delayedItem = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.pendingDelayedWorkItem = nil
                self.applyNow()
            }
            pendingDelayedWorkItem = delayedItem
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08, execute: delayedItem)
        }

        func applyNow() {
            guard isEnabled, window != nil else { return }
            guard let hostVC = enclosingViewController() else { return }
            hierarchyWalkCount += 1
            let targetVC: UIViewController = hostVC.navigationController ?? hostVC
            let clearColor = TransparentNavigationContainerApplier.clearFillColor

            // Clear the ancestor spine from this probe up to (and including) the enclosing navigation controller.
            var cursor = superview
            while let current = cursor {
                if !Self.shouldSkipView(current) {
                    let typeName = String(describing: type(of: current))
                    if current === hostVC.view
                        || current === targetVC.view
                        || Self.isContainerTypeName(typeName) {
                        current.isOpaque = false
                        current.backgroundColor = clearColor
                        TransparentNavigationContainerApplier.markTransparent(current)
                    }
                }
                if current === targetVC.view {
                    break
                }
                cursor = current.superview
            }

            // Clear the enclosing navigation controller, its child VCs, and structural container subviews.
            Self.clearControllerHierarchy(targetVC, clearColor: clearColor)
            lastAppliedState = currentState
        }

        private func enclosingViewController() -> UIViewController? {
            var responder: UIResponder? = next
            while let current = responder {
                if let vc = current as? UIViewController {
                    return vc
                }
                responder = current.next
            }
            return nil
        }

        private static func shouldSkipView(_ view: UIView) -> Bool {
            view is UIControl
                || view is UILabel
                || view is UIImageView
                || view is UISlider
                || view is UISwitch
                || view is UICollectionViewCell
                || view is UITableViewCell
        }

        private static func isContainerTypeName(_ typeName: String) -> Bool {
            typeName.contains("LayoutContainer")
                || typeName.contains("Navigation")
                || typeName.contains("TransitionView")
                || typeName.contains("WrapperView")
                || typeName.contains("Hosting")
                || typeName.contains("Backdrop")
                || typeName.contains("Column")
                || typeName.contains("SplitView")
        }

        private static func clearControllerHierarchy(_ vc: UIViewController, clearColor: UIColor) {
            vc.view.isOpaque = false
            vc.view.backgroundColor = clearColor
            TransparentNavigationContainerApplier.markTransparent(vc.view)
            clearStructuralSubviews(in: vc.view, clearColor: clearColor, depth: 0)
            for child in vc.children {
                clearControllerHierarchy(child, clearColor: clearColor)
            }
        }

        private static func clearStructuralSubviews(in view: UIView, clearColor: UIColor, depth: Int) {
            guard depth < 16 else { return }
            if shouldSkipView(view) { return }

            let typeName = String(describing: type(of: view))
            if view is UICollectionView || view is UITableView {
                view.isOpaque = false
                view.backgroundColor = clearColor
                TransparentNavigationContainerApplier.markTransparent(view)
                return
            } else if isContainerTypeName(typeName) {
                view.isOpaque = false
                if view.backgroundColor != nil {
                    view.backgroundColor = clearColor
                }
                TransparentNavigationContainerApplier.markTransparent(view)
            }

            #if targetEnvironment(macCatalyst)
            if let effectView = view as? UIVisualEffectView,
               typeName.contains("BarBackground") || typeName.contains("Navigation") {
                effectView.isHidden = true
            }
            #endif

            for subview in view.subviews {
                clearStructuralSubviews(in: subview, clearColor: clearColor, depth: depth + 1)
            }
        }
    }
}
