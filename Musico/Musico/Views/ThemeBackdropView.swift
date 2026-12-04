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
}
