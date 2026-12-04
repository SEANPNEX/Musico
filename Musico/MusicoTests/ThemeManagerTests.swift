import SwiftUI
import UIKit
import XCTest
@testable import Musico

@MainActor
final class ThemeManagerTests: XCTestCase {
    private func makeTempDir() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("ThemeManagerTests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: url)
        }
        return url
    }

    func testDefaultsAndPersistenceRoundTrip() {
        let dir = makeTempDir()
        let manager = ThemeManager(directory: dir)
        XCTAssertEqual(manager.settings, AppearanceSettings())
        XCTAssertNil(manager.activeBackgroundHex)
        XCTAssertNil(manager.resolvedForegroundHex)
        XCTAssertNil(manager.preferredColorScheme)
        XCTAssertEqual(manager.activeAccentHex, "#E85440")
        XCTAssertEqual(manager.effectiveBackgroundOpacity, 1.0)
        XCTAssertFalse(manager.hasCustomBackdrop)

        manager.setThemeMode(.dark)
        manager.setBackgroundPreset(.midnight)
        manager.setForegroundPreset(.ocean)
        manager.setCustomForegroundHex("#FAFAFC")
        manager.setBackgroundImageOpacity(0.55)
        manager.setBackgroundOpacity(0.75)

        let reloaded = ThemeManager(directory: dir)
        XCTAssertEqual(reloaded.settings.themeMode, .dark)
        XCTAssertEqual(reloaded.settings.backgroundPreset, .midnight)
        XCTAssertEqual(reloaded.settings.foregroundPreset, .ocean)
        XCTAssertEqual(reloaded.settings.customForegroundHex, "#FAFAFC")
        XCTAssertEqual(reloaded.settings.backgroundImageOpacity, 0.55, accuracy: 0.0001)
        XCTAssertEqual(reloaded.settings.backgroundOpacity, 0.75, accuracy: 0.0001)
        XCTAssertEqual(reloaded.activeAccentHex, "#2563EB")
        XCTAssertEqual(reloaded.resolvedForegroundHex, "#FAFAFC")
        XCTAssertTrue(reloaded.hasCustomBackdrop)

        #if targetEnvironment(macCatalyst)
        XCTAssertEqual(reloaded.effectiveBackgroundOpacity, 0.75, accuracy: 0.0001)
        XCTAssertTrue(reloaded.isWindowTranslucent)
        #else
        XCTAssertEqual(reloaded.effectiveBackgroundOpacity, 1.0, accuracy: 0.0001)
        XCTAssertFalse(reloaded.isWindowTranslucent)
        #endif
    }

    func testOpacityClampingAndNonFiniteHandling() {
        let dir = makeTempDir()
        let manager = ThemeManager(directory: dir)

        manager.setBackgroundImageOpacity(0.01)
        XCTAssertEqual(manager.settings.backgroundImageOpacity, 0.10, accuracy: 0.0001)
        manager.setBackgroundImageOpacity(2.5)
        XCTAssertEqual(manager.settings.backgroundImageOpacity, 1.0, accuracy: 0.0001)
        manager.setBackgroundImageOpacity(.nan)
        XCTAssertEqual(manager.settings.backgroundImageOpacity, AppearanceSettings.defaultBackgroundImageOpacity, accuracy: 0.0001)

        manager.setBackgroundOpacity(0.05)
        XCTAssertEqual(manager.settings.backgroundOpacity, 0.15, accuracy: 0.0001)
        manager.setBackgroundOpacity(3.0)
        XCTAssertEqual(manager.settings.backgroundOpacity, 1.0, accuracy: 0.0001)
        manager.setBackgroundOpacity(.infinity)
        XCTAssertEqual(manager.settings.backgroundOpacity, AppearanceSettings.defaultBackgroundOpacity, accuracy: 0.0001)

        manager.setSidebarOpacity(0.05)
        XCTAssertEqual(manager.settings.sidebarOpacity ?? -1, 0.15, accuracy: 0.0001)
        manager.setSidebarOpacity(2.0)
        XCTAssertEqual(manager.settings.sidebarOpacity ?? -1, 1.0, accuracy: 0.0001)
        manager.setSidebarOpacity(.nan)
        XCTAssertEqual(manager.settings.sidebarOpacity ?? -1, AppearanceSettings.defaultBackgroundOpacity, accuracy: 0.0001)
        manager.setSidebarOpacity(nil)
        XCTAssertNil(manager.settings.sidebarOpacity)
    }

    func testHexParsingAndFormatting() {
        XCTAssertEqual(ThemeColorHex.normalize("e85440"), "#E85440")
        XCTAssertEqual(ThemeColorHex.normalize(" #0f172a "), "#0F172A")
        XCTAssertEqual(ThemeColorHex.normalize("#abc"), "#AABBCC")
        XCTAssertNil(ThemeColorHex.normalize("not-a-hex"))
        XCTAssertNil(ThemeColorHex.normalize("#12345"))
        XCTAssertNil(ThemeColorHex.normalize("#GGGGGG"))

        let uiColor = UIColor(hex: "#2563EB")
        XCTAssertNotNil(uiColor)
        XCTAssertEqual(uiColor?.hexString, "#2563EB")

        let swiftUIColor = Color(hex: "#10B981")
        XCTAssertNotNil(swiftUIColor)
        XCTAssertEqual(swiftUIColor?.toHexString(), "#10B981")

        XCTAssertNil(Color(hex: "invalid"))
        XCTAssertNil(UIColor(hex: "invalid"))
    }

    func testAdaptiveContrastLuminance() {
        let dir = makeTempDir()
        let manager = ThemeManager(directory: dir)

        let darkPresets: [BackgroundColorPreset] = [.obsidian, .midnight, .warmCharcoal, .forestNight]
        for preset in darkPresets {
            manager.setBackgroundPreset(preset)
            XCTAssertEqual(manager.resolvedForegroundHex, "#F5F5F7", "Expected light text on \(preset)")
            XCTAssertEqual(manager.preferredColorScheme, .dark, "Expected dark scheme on \(preset)")
            XCTAssertNotNil(manager.primaryForegroundColor)
            XCTAssertNotNil(manager.secondaryForegroundColor)
        }

        let lightPresets: [BackgroundColorPreset] = [.paper, .mist, .blossom]
        for preset in lightPresets {
            manager.setBackgroundPreset(preset)
            XCTAssertEqual(manager.resolvedForegroundHex, "#141416", "Expected dark text on \(preset)")
            XCTAssertEqual(manager.preferredColorScheme, .light, "Expected light scheme on \(preset)")
        }

        // Custom dark background -> light text
        manager.setCustomBackgroundHex("#111827")
        XCTAssertEqual(manager.settings.backgroundPreset, .custom)
        XCTAssertEqual(manager.activeBackgroundHex, "#111827")
        XCTAssertEqual(manager.resolvedForegroundHex, "#F5F5F7")
        XCTAssertEqual(manager.preferredColorScheme, .dark)

        // Custom light background -> dark text
        manager.setCustomBackgroundHex("#F3F4F6")
        XCTAssertEqual(manager.resolvedForegroundHex, "#141416")
        XCTAssertEqual(manager.preferredColorScheme, .light)

        // Custom foreground overrides adaptive foreground
        manager.setCustomForegroundHex("#224466")
        XCTAssertEqual(manager.resolvedForegroundHex, "#224466")

        // Clearing custom foreground returns to adaptive contrast
        manager.setCustomForegroundHex(nil)
        XCTAssertEqual(manager.resolvedForegroundHex, "#141416")

        // Custom accent hex
        manager.setCustomAccentHex("#336699")
        XCTAssertEqual(manager.settings.foregroundPreset, .custom)
        XCTAssertEqual(manager.activeAccentHex, "#336699")

        // Luminance formula check: 0.2126*R + 0.7152*G + 0.0722*B
        let greenLum = ThemeColorHex.relativeLuminance(hex: "#00FF00") ?? -1
        XCTAssertEqual(greenLum, 0.7152, accuracy: 0.0001)
    }

    func testBackgroundImageImportSupersedesPreviousClearAndReset() throws {
        let dir = makeTempDir()
        let manager = ThemeManager(directory: dir)

        try manager.importBackgroundImage(data: Data([0x89, 0x50, 0x4E, 0x47]), fileExtension: "png")
        XCTAssertEqual(manager.settings.backgroundImageFileName, "background.png")
        let firstURL = try XCTUnwrap(manager.backgroundImageURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: firstURL.path))

        // Importing a new extension should delete the old background.png file
        let sourceURL = dir.appendingPathComponent("wallpaper.jpg")
        try Data([0xFF, 0xD8, 0xFF, 0xE0]).write(to: sourceURL)
        try manager.importBackgroundImage(from: sourceURL)
        XCTAssertEqual(manager.settings.backgroundImageFileName, "background.jpg")
        let secondURL = try XCTUnwrap(manager.backgroundImageURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: secondURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: firstURL.path))

        manager.clearBackgroundImage()
        XCTAssertNil(manager.settings.backgroundImageFileName)
        XCTAssertNil(manager.backgroundImageURL)
        XCTAssertFalse(FileManager.default.fileExists(atPath: secondURL.path))

        // Re-import and verify resetToDefaults removes image & restores all defaults
        try manager.importBackgroundImage(data: Data([0x01, 0x02, 0x03]), fileExtension: "webp")
        manager.setThemeMode(.light)
        manager.setBackgroundPreset(.obsidian)
        manager.setForegroundPreset(.emerald)
        manager.setBackgroundImageOpacity(0.8)
        manager.setBackgroundOpacity(0.5)
        let thirdURL = try XCTUnwrap(manager.backgroundImageURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: thirdURL.path))

        manager.resetToDefaults()
        XCTAssertEqual(manager.settings, AppearanceSettings())
        XCTAssertNil(manager.backgroundImageURL)
        XCTAssertFalse(FileManager.default.fileExists(atPath: thirdURL.path))

        let reloaded = ThemeManager(directory: dir)
        XCTAssertEqual(reloaded.settings, AppearanceSettings())
    }

    func testBlurLyricsTypographyAndBackwardCompatibleDecoding() throws {
        let dir = makeTempDir()
        // Legacy JSON missing backgroundImageBlur, lyricsFontSize, lyricsAlignment
        let legacyJSON = """
        {
          "themeMode": "dark",
          "backgroundPreset": "obsidian",
          "foregroundPreset": "emerald",
          "backgroundImageOpacity": 0.6,
          "backgroundOpacity": 0.8
        }
        """
        try Data(legacyJSON.utf8).write(to: dir.appendingPathComponent("appearance.json"))

        let manager = ThemeManager(directory: dir)
        XCTAssertEqual(manager.settings.themeMode, .dark)
        XCTAssertEqual(manager.settings.backgroundPreset, .obsidian)
        XCTAssertEqual(manager.settings.foregroundPreset, .emerald)
        XCTAssertEqual(manager.settings.sidebarBackgroundPreset, .default)
        XCTAssertNil(manager.settings.customSidebarBackgroundHex)
        XCTAssertNil(manager.settings.sidebarOpacity)
        XCTAssertEqual(manager.settings.backgroundImageBlur, 0.0, accuracy: 0.0001)
        XCTAssertEqual(manager.settings.lyricsFontSize, .medium)
        XCTAssertEqual(manager.settings.lyricsAlignment, .leading)

        // Clamping and non-finite blur
        manager.setBackgroundImageBlur(-5)
        XCTAssertEqual(manager.settings.backgroundImageBlur, 0.0, accuracy: 0.0001)
        manager.setBackgroundImageBlur(99)
        XCTAssertEqual(manager.settings.backgroundImageBlur, 24.0, accuracy: 0.0001)
        manager.setBackgroundImageBlur(.nan)
        XCTAssertEqual(manager.settings.backgroundImageBlur, 0.0, accuracy: 0.0001)
        manager.setBackgroundImageBlur(12)

        manager.setLyricsFontSize(.large)
        manager.setLyricsAlignment(.center)

        let reloaded = ThemeManager(directory: dir)
        XCTAssertEqual(reloaded.settings.backgroundImageBlur, 12.0, accuracy: 0.0001)
        XCTAssertEqual(reloaded.settings.lyricsFontSize, .large)
        XCTAssertEqual(reloaded.settings.lyricsAlignment, .center)
    }

    func testWCAGContrastRatioAndAutoFixContrast() {
        let maxRatio = ThemeColorHex.contrastRatio(hexA: "#FFFFFF", hexB: "#000000") ?? 0
        XCTAssertEqual(maxRatio, 21.0, accuracy: 0.01)
        let sameRatio = ThemeColorHex.contrastRatio(hexA: "#336699", hexB: "#336699") ?? 0
        XCTAssertEqual(sameRatio, 1.0, accuracy: 0.001)

        // Linearized sRGB check for mid-gray #808080 (~0.21586)
        let grayLum = ThemeColorHex.relativeLuminance(hex: "#808080") ?? -1
        XCTAssertEqual(grayLum, 0.21586, accuracy: 0.001)

        let dir = makeTempDir()
        let manager = ThemeManager(directory: dir)
        manager.setCustomBackgroundHex("#111827")
        manager.setCustomForegroundHex("#1F2937")
        manager.setCustomAccentHex("#1E293B")
        XCTAssertTrue(manager.hasLowContrast(fallbackScheme: .dark))
        XCTAssertLessThan(manager.foregroundContrastRatio(fallbackScheme: .dark), 4.5)
        XCTAssertLessThan(manager.accentContrastRatio(fallbackScheme: .dark), 3.0)

        manager.autoFixContrast(fallbackScheme: .dark)
        XCTAssertFalse(manager.hasLowContrast(fallbackScheme: .dark))
        XCTAssertGreaterThanOrEqual(manager.foregroundContrastRatio(fallbackScheme: .dark), 4.5)
        XCTAssertGreaterThanOrEqual(manager.accentContrastRatio(fallbackScheme: .dark), 3.0)

        // Also test light background low contrast auto-fix
        manager.setCustomBackgroundHex("#F8FAFC")
        manager.setCustomForegroundHex("#E2E8F0")
        manager.setCustomAccentHex("#F1F5F9")
        XCTAssertTrue(manager.hasLowContrast(fallbackScheme: .light))
        manager.autoFixContrast(fallbackScheme: .light)
        XCTAssertFalse(manager.hasLowContrast(fallbackScheme: .light))
        XCTAssertGreaterThanOrEqual(manager.foregroundContrastRatio(fallbackScheme: .light), 4.5)
        XCTAssertGreaterThanOrEqual(manager.accentContrastRatio(fallbackScheme: .light), 3.0)
    }

    func testSidebarThemingOpacityAndPersistence() {
        let dir = makeTempDir()
        let manager = ThemeManager(directory: dir)

        // Default follows main; sidebar itself stays opaque (1.0) on Apple platforms
        XCTAssertEqual(manager.settings.sidebarBackgroundPreset, .default)
        XCTAssertNil(manager.activeSidebarBackgroundHex)
        XCTAssertNil(manager.sidebarColorSchemeOverride)
        XCTAssertFalse(manager.hasCustomSidebarBackdrop)
        XCTAssertEqual(manager.effectiveSidebarOpacity, 1.0, accuracy: 0.0001)

        // Adjusting main backgroundOpacity does not make the sidebar translucent
        manager.setBackgroundOpacity(0.5)
        XCTAssertEqual(manager.effectiveSidebarOpacity, 1.0, accuracy: 0.0001)
        XCTAssertFalse(manager.hasCustomSidebarBackdrop)

        // Legacy sidebarOpacity field still clamps/persists without making window or sidebar translucent
        manager.setBackgroundOpacity(1.0)
        manager.setSidebarOpacity(0.35)
        XCTAssertEqual(manager.settings.sidebarOpacity ?? -1, 0.35, accuracy: 0.0001)
        XCTAssertEqual(manager.effectiveSidebarOpacity, 1.0, accuracy: 0.0001)
        XCTAssertFalse(manager.isWindowTranslucent)

        // Preset sidebar colors drive sidebarColorSchemeOverride and sidebarPrimaryForegroundColor
        manager.setSidebarBackgroundPreset(.midnight)
        XCTAssertEqual(manager.activeSidebarBackgroundHex, "#0F172A")
        XCTAssertEqual(manager.sidebarColorSchemeOverride, .dark)
        XCTAssertEqual(manager.resolvedSidebarForegroundHex, AppearanceSettings.lightForegroundHex)
        XCTAssertNotNil(manager.sidebarPrimaryForegroundColor)
        XCTAssertTrue(manager.hasCustomSidebarBackdrop)

        manager.setSidebarBackgroundPreset(.paper)
        XCTAssertEqual(manager.activeSidebarBackgroundHex, "#F8F6F1")
        XCTAssertEqual(manager.sidebarColorSchemeOverride, .light)
        XCTAssertEqual(manager.resolvedSidebarForegroundHex, AppearanceSettings.darkForegroundHex)

        // Custom sidebar hex
        manager.setCustomSidebarBackgroundHex("#102A43")
        XCTAssertEqual(manager.settings.sidebarBackgroundPreset, .custom)
        XCTAssertEqual(manager.activeSidebarBackgroundHex, "#102A43")
        XCTAssertEqual(manager.sidebarColorSchemeOverride, .dark)

        // Persistence round-trip
        let reloaded = ThemeManager(directory: dir)
        XCTAssertEqual(reloaded.settings.sidebarBackgroundPreset, .custom)
        XCTAssertEqual(reloaded.settings.customSidebarBackgroundHex, "#102A43")
        XCTAssertEqual(reloaded.settings.sidebarOpacity ?? -1, 0.35, accuracy: 0.0001)
        XCTAssertEqual(reloaded.effectiveSidebarOpacity, 1.0, accuracy: 0.0001)
        XCTAssertEqual(reloaded.sidebarColorSchemeOverride, .dark)
    }

    func testHSBColorConversionsAndFallbacks() {
        XCTAssertEqual(ThemeColorHex.hsbToHex(HSBColor(hue: 0, saturation: 1, brightness: 1)), "#FF0000")
        XCTAssertEqual(ThemeColorHex.hsbToHex(HSBColor(hue: 60, saturation: 1, brightness: 1)), "#FFFF00")
        XCTAssertEqual(ThemeColorHex.hsbToHex(HSBColor(hue: 120, saturation: 1, brightness: 1)), "#00FF00")
        XCTAssertEqual(ThemeColorHex.hsbToHex(HSBColor(hue: 180, saturation: 1, brightness: 1)), "#00FFFF")
        XCTAssertEqual(ThemeColorHex.hsbToHex(HSBColor(hue: 240, saturation: 1, brightness: 1)), "#0000FF")
        XCTAssertEqual(ThemeColorHex.hsbToHex(HSBColor(hue: 300, saturation: 1, brightness: 1)), "#FF00FF")
        XCTAssertEqual(ThemeColorHex.hsbToHex(HSBColor(hue: 360, saturation: 1, brightness: 1)), "#FF0000")

        // Hue normalization handles negative, wrap-around, and non-finite inputs
        XCTAssertEqual(ThemeColorHex.normalizeHue(-60), 300, accuracy: 0.0001)
        XCTAssertEqual(ThemeColorHex.normalizeHue(420), 60, accuracy: 0.0001)
        XCTAssertEqual(ThemeColorHex.normalizeHue(.nan), 0, accuracy: 0.0001)

        // All background & foreground presets round-trip through HSB cleanly
        let presetHexes = BackgroundColorPreset.allCases.compactMap(\.hexString)
            + ForegroundColorPreset.allCases.compactMap(\.accentHex)
        for hex in presetHexes {
            let hsb = ThemeColorHex.hexToHSB(hex)
            XCTAssertNotNil(hsb, "Expected valid HSB conversion for \(hex)")
            if let hsb {
                XCTAssertEqual(ThemeColorHex.hsbToHex(hsb), hex)
            }
        }

        // Neutral colors preserve fallback hue/saturation when requested
        let blackDefault = ThemeColorHex.hexToHSB("#000000")!
        XCTAssertEqual(blackDefault, HSBColor(hue: 0, saturation: 0, brightness: 0))
        let whiteDefault = ThemeColorHex.hexToHSB("#FFFFFF")!
        XCTAssertEqual(whiteDefault, HSBColor(hue: 0, saturation: 0, brightness: 1))

        let blackPreserved = ThemeColorHex.hexToHSB("#000000", fallbackHue: 215, fallbackSaturation: 0.72)!
        XCTAssertEqual(blackPreserved.hue, 215, accuracy: 0.0001)
        XCTAssertEqual(blackPreserved.saturation, 0.72, accuracy: 0.0001)
        XCTAssertEqual(blackPreserved.brightness, 0, accuracy: 0.0001)

        let grayPreserved = ThemeColorHex.hexToHSB("#808080", fallbackHue: 145, fallbackSaturation: 0.6)!
        XCTAssertEqual(grayPreserved.hue, 145, accuracy: 0.0001)
        XCTAssertEqual(grayPreserved.saturation, 0, accuracy: 0.0001)
        XCTAssertEqual(grayPreserved.brightness, 128.0 / 255.0, accuracy: 0.005)
    }

    func testProminentAccentForegroundContrast() {
        let dir = makeTempDir()
        let manager = ThemeManager(directory: dir)

        let whiteForegroundPresets: [ForegroundColorPreset] = [
            .coral, .ocean, .emerald, .amethyst, .rose, .monochrome
        ]
        for preset in whiteForegroundPresets {
            manager.setForegroundPreset(preset)
            XCTAssertEqual(
                manager.prominentAccentForegroundHex,
                "#FFFFFF",
                "Expected white prominent foreground for preset \(preset.rawValue)"
            )
        }

        manager.setForegroundPreset(.amber)
        XCTAssertEqual(manager.prominentAccentForegroundHex, AppearanceSettings.darkForegroundHex)

        manager.setCustomAccentHex("#FDE047")
        XCTAssertEqual(manager.prominentAccentForegroundHex, AppearanceSettings.darkForegroundHex)

        manager.setCustomAccentHex("#FFFFFF")
        XCTAssertEqual(manager.prominentAccentForegroundHex, AppearanceSettings.darkForegroundHex)

        manager.setCustomAccentHex("#111827")
        XCTAssertEqual(manager.prominentAccentForegroundHex, "#FFFFFF")
    }

    func testBackdropBlurCacheQuantizesAndCachesProcessedImages() {
        XCTAssertEqual(BackdropBlurCache.quantizedBlurKey(-5), 0)
        XCTAssertEqual(BackdropBlurCache.quantizedBlurKey(.nan), 0)
        XCTAssertEqual(BackdropBlurCache.quantizedBlurKey(0), 0)
        XCTAssertEqual(BackdropBlurCache.quantizedBlurKey(12.25), 25)
        XCTAssertEqual(BackdropBlurCache.quantizedBlurKey(100), 128)

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 200, height: 120), format: format)
        let source = renderer.image { ctx in
            UIColor.systemPink.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 200, height: 120))
            UIColor.systemBlue.setFill()
            ctx.fill(CGRect(x: 40, y: 20, width: 80, height: 80))
        }

        let cache = BackdropBlurCache()
        let passthrough = cache.processedImage(from: source, cacheKey: "unit-bg", blurRadius: 0, saturation: 1.0)
        XCTAssertTrue(passthrough === source)

        let blurredFirst = cache.processedImage(from: source, cacheKey: "unit-bg", blurRadius: 12, saturation: 1.0)
        XCTAssertFalse(blurredFirst === source)
        XCTAssertEqual(blurredFirst.size.width, 200, accuracy: 1)
        XCTAssertEqual(blurredFirst.size.height, 120, accuracy: 1)

        let blurredSecond = cache.processedImage(from: source, cacheKey: "unit-bg", blurRadius: 12, saturation: 1.0)
        XCTAssertTrue(blurredFirst === blurredSecond, "Expected repeated blur lookup to hit NSCache")

        let saturated = cache.processedImage(from: source, cacheKey: "unit-hero", blurRadius: 28, saturation: 1.25, maxDimension: 120)
        XCTAssertLessThanOrEqual(max(saturated.size.width, saturated.size.height), 120)
    }

    func testToolbarForegroundColorTracksGlobalTextColor() {
        let dir = makeTempDir()
        let manager = ThemeManager(directory: dir)

        // Default theme falls back cleanly to system .primary when no custom/adaptive foreground is active.
        XCTAssertNil(manager.primaryForegroundColor)
        XCTAssertEqual(manager.toolbarForegroundColor, Color.primary)

        // Light custom background resolves to dark foreground #141416.
        manager.setBackgroundPreset(.paper)
        XCTAssertEqual(manager.resolvedForegroundHex, AppearanceSettings.darkForegroundHex)
        XCTAssertEqual(
            UIColor(manager.toolbarForegroundColor).hexString,
            AppearanceSettings.darkForegroundHex
        )

        // Dark custom background resolves to light foreground #F5F5F7.
        manager.setBackgroundPreset(.midnight)
        XCTAssertEqual(manager.resolvedForegroundHex, AppearanceSettings.lightForegroundHex)
        XCTAssertEqual(
            UIColor(manager.toolbarForegroundColor).hexString,
            AppearanceSettings.lightForegroundHex
        )

        // Explicit custom global text color overrides adaptive foreground on toolbar menus too.
        manager.setCustomForegroundHex("#224466")
        XCTAssertEqual(
            UIColor(manager.toolbarForegroundColor).hexString,
            "#224466"
        )
    }
}
