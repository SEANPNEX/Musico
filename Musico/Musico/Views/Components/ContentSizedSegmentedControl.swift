import SwiftUI
import UIKit

/// Pure width calculator for `ContentSizedSegmentedControl` so unit tests can verify
/// that longer labels (such as "Not Lately" or 4-character CJK titles) receive enough
/// horizontal breathing room inside Liquid Glass segmented controls.
enum ContentSizedSegmentedControlLayout {
    static let defaultHorizontalPadding: CGFloat = 26
    static let minimumSegmentWidth: CGFloat = 44

    static func segmentWidths(
        forTitles titles: [String],
        font: UIFont = .systemFont(ofSize: 13, weight: .medium),
        availableWidth: CGFloat? = nil,
        horizontalPadding: CGFloat = defaultHorizontalPadding
    ) -> [CGFloat] {
        guard !titles.isEmpty else { return [] }
        let attrs: [NSAttributedString.Key: Any] = [.font: font]
        let ideal = titles.map { title -> CGFloat in
            let textWidth = ceil((title as NSString).size(withAttributes: attrs).width)
            return max(minimumSegmentWidth, textWidth + horizontalPadding)
        }
        let idealTotal = ideal.reduce(0, +)
        guard let availableWidth,
              availableWidth.isFinite,
              availableWidth > 0,
              idealTotal > availableWidth else {
            return ideal
        }
        // Scale down proportionally so longer titles keep proportionally more space
        // instead of equal-width truncation.
        let scale = availableWidth / idealTotal
        return ideal.map { max(28, floor($0 * scale)) }
    }
}

/// Native `UISegmentedControl` wrapper that apportions segment widths by content
/// so multi-word or localized labels never clip against Liquid Glass segment capsules.
struct ContentSizedSegmentedControl<Item: Hashable & Identifiable>: UIViewRepresentable {
    let items: [Item]
    let selection: Binding<Item>
    let title: (Item) -> String
    var onSelect: ((Item) -> Void)? = nil

    final class Coordinator: NSObject {
        var parent: ContentSizedSegmentedControl

        init(parent: ContentSizedSegmentedControl) {
            self.parent = parent
        }

        @objc func valueChanged(_ sender: UISegmentedControl) {
            let idx = sender.selectedSegmentIndex
            guard idx >= 0, idx < parent.items.count else { return }
            let chosen = parent.items[idx]
            if let onSelect = parent.onSelect {
                onSelect(chosen)
            } else {
                parent.selection.wrappedValue = chosen
            }
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIView(context: Context) -> UISegmentedControl {
        let control = UISegmentedControl(items: items.map(title))
        control.apportionsSegmentWidthsByContent = true
        control.setContentHuggingPriority(.required, for: .horizontal)
        control.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        control.addTarget(context.coordinator, action: #selector(Coordinator.valueChanged(_:)), for: .valueChanged)
        syncSegments(control, availableWidth: nil)
        return control
    }

    func updateUIView(_ uiView: UISegmentedControl, context: Context) {
        context.coordinator.parent = self
        if !uiView.apportionsSegmentWidthsByContent {
            uiView.apportionsSegmentWidthsByContent = true
        }
        let currentWidth: CGFloat? = uiView.bounds.width > 0 ? uiView.bounds.width : nil
        syncSegments(uiView, availableWidth: currentWidth)
    }

    func sizeThatFits(
        _ proposal: ProposedViewSize,
        uiView: UISegmentedControl,
        context: Context
    ) -> CGSize? {
        let titles = items.map(title)
        let widths = ContentSizedSegmentedControlLayout.segmentWidths(
            forTitles: titles,
            font: Self.measurementFont,
            availableWidth: proposal.width
        )
        let totalWidth = widths.reduce(0, +)
        if uiView.numberOfSegments == widths.count {
            for (index, width) in widths.enumerated() {
                if abs(uiView.widthForSegment(at: index) - width) > 0.5 {
                    uiView.setWidth(width, forSegmentAt: index)
                }
            }
        }
        let intrinsicHeight = uiView.intrinsicContentSize.height
        let height = intrinsicHeight > 0 ? intrinsicHeight : 32
        let clampedWidth: CGFloat
        if let proposedWidth = proposal.width, proposedWidth.isFinite, proposedWidth > 0 {
            clampedWidth = min(totalWidth, proposedWidth)
        } else {
            clampedWidth = totalWidth
        }
        return CGSize(width: ceil(clampedWidth), height: ceil(height))
    }

    private static var measurementFont: UIFont {
        #if targetEnvironment(macCatalyst)
        .systemFont(ofSize: 13.5, weight: .semibold)
        #else
        .systemFont(ofSize: 13, weight: .semibold)
        #endif
    }

    private func syncSegments(_ control: UISegmentedControl, availableWidth: CGFloat?) {
        let titles = items.map(title)
        if control.numberOfSegments != titles.count {
            control.removeAllSegments()
            for (index, label) in titles.enumerated() {
                control.insertSegment(withTitle: label, at: index, animated: false)
            }
        } else {
            for (index, label) in titles.enumerated() {
                if control.titleForSegment(at: index) != label {
                    control.setTitle(label, forSegmentAt: index)
                }
            }
        }

        let widths = ContentSizedSegmentedControlLayout.segmentWidths(
            forTitles: titles,
            font: Self.measurementFont,
            availableWidth: availableWidth
        )
        for (index, width) in widths.enumerated() {
            if abs(control.widthForSegment(at: index) - width) > 0.5 {
                control.setWidth(width, forSegmentAt: index)
            }
        }

        let selectedIndex = items.firstIndex(of: selection.wrappedValue) ?? UISegmentedControl.noSegment
        if control.selectedSegmentIndex != selectedIndex {
            control.selectedSegmentIndex = selectedIndex
        }
    }
}
