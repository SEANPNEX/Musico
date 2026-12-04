import SwiftUI

/// How the main window is arranged: tabs on phones and narrow windows, a sidebar on wide ones.
enum AppLayout: Equatable {
    case tabs, sidebar

    /// Narrowest window that still fits a sidebar, the content and the player bar comfortably.
    static let minimumSidebarWidth: CGFloat = 700
    /// Narrowest content container that can fit a side-by-side detail hero (artwork + Play/Shuffle buttons).
    static let minimumWideHeroWidth: CGFloat = 520

    static func resolve(width: CGFloat, compactWidth: Bool, phone: Bool) -> AppLayout {
        !phone && !compactWidth && width >= minimumSidebarWidth ? .sidebar : .tabs
    }

    /// On macOS Catalyst the dedicated player always fills the window (single- or two-column)
    /// instead of falling back to a small floating modal sheet at narrow widths.
    static func usesInWindowPlayer(for layout: AppLayout, isMacCatalyst: Bool) -> Bool {
        isMacCatalyst || layout == .sidebar
    }

    /// Side-by-side detail hero layout (Album, Artist, Playlist) only fits when the container is
    /// wide enough for artwork plus action buttons without horizontal overflow.
    static func usesWideDetailHero(
        forWidth width: CGFloat,
        isRegularSizeClass: Bool,
        isMacCatalyst: Bool
    ) -> Bool {
        if width.isFinite && width > 0 {
            return width >= minimumWideHeroWidth && (isMacCatalyst || isRegularSizeClass)
        }
        return isMacCatalyst || isRegularSizeClass
    }
}

/// What the right-hand panel of the sidebar layout shows.
enum SidePanel: String {
    case queue, lyrics
}

/// Computes fixed-size grid columns on wide screens so toggling the inspector does not resize cards.
struct StableCardGridLayout: Equatable {
    let cardWidth: CGFloat
    let horizontalSpacing: CGFloat
    let compactMinimumWidth: CGFloat

    static let playlists = StableCardGridLayout(cardWidth: 176, horizontalSpacing: 18, compactMinimumWidth: 156)
    static let albums = StableCardGridLayout(cardWidth: 168, horizontalSpacing: 16, compactMinimumWidth: 150)

    static func usesFixedCardSize(compactWidth: Bool, isMacCatalyst: Bool) -> Bool {
        isMacCatalyst || !compactWidth
    }

    static func availableContentWidth(containerWidth: CGFloat, horizontalPadding: CGFloat) -> CGFloat {
        guard containerWidth.isFinite else { return 0 }
        let padding = horizontalPadding.isFinite ? max(0, horizontalPadding) : 0
        return max(0, containerWidth - padding * 2)
    }

    func shouldAnimateColumnReflow(
        previousAvailableWidth: CGFloat,
        newAvailableWidth: CGFloat,
        usesFixedSize: Bool
    ) -> Bool {
        guard usesFixedSize,
              previousAvailableWidth.isFinite, previousAvailableWidth > 0,
              newAvailableWidth.isFinite, newAvailableWidth > 0 else {
            return false
        }
        return columnCount(forAvailableWidth: previousAvailableWidth) != columnCount(forAvailableWidth: newAvailableWidth)
            && resolvedCardWidth(forAvailableWidth: previousAvailableWidth) == resolvedCardWidth(forAvailableWidth: newAvailableWidth)
    }

    func columnCount(forAvailableWidth availableWidth: CGFloat) -> Int {
        guard availableWidth.isFinite, availableWidth > 0 else { return 1 }
        return max(1, Int(floor((availableWidth + horizontalSpacing) / (cardWidth + horizontalSpacing))))
    }

    func resolvedCardWidth(forAvailableWidth availableWidth: CGFloat) -> CGFloat {
        guard availableWidth.isFinite, availableWidth > 0 else { return cardWidth }
        return min(cardWidth, availableWidth)
    }

    func resolvedGridWidth(forAvailableWidth availableWidth: CGFloat) -> CGFloat? {
        guard availableWidth.isFinite, availableWidth > 0 else { return nil }
        let count = columnCount(forAvailableWidth: availableWidth)
        let width = resolvedCardWidth(forAvailableWidth: availableWidth)
        let total = CGFloat(count) * width + CGFloat(max(0, count - 1)) * horizontalSpacing
        return min(availableWidth, total)
    }

    func columns(forAvailableWidth availableWidth: CGFloat, usesFixedSize: Bool) -> [GridItem] {
        guard usesFixedSize else {
            return [GridItem(.adaptive(minimum: compactMinimumWidth), spacing: horizontalSpacing)]
        }
        guard availableWidth > 0 else {
            return [GridItem(.adaptive(minimum: compactMinimumWidth, maximum: cardWidth), spacing: horizontalSpacing)]
        }
        let width = resolvedCardWidth(forAvailableWidth: availableWidth)
        return Array(
            repeating: GridItem(.flexible(minimum: 0, maximum: width), spacing: horizontalSpacing, alignment: .top),
            count: columnCount(forAvailableWidth: availableWidth)
        )
    }
}

private struct IsInSplitViewDetailKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// True for views hosted inside `SidebarRootView`'s `NavigationSplitView` detail column.
    var isInSplitViewDetail: Bool {
        get { self[IsInSplitViewDetailKey.self] }
        set { self[IsInSplitViewDetailKey.self] = newValue }
    }
}
