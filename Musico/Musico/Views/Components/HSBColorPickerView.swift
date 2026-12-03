import SwiftUI

struct HSBColorPickerView: View {
    let title: String
    @Binding var hex: String
    var clearActionLabel: String? = nil
    var onClear: (() -> Void)? = nil

    @State private var hsb: HSBColor
    @State private var hexText: String
    @FocusState private var isHexFocused: Bool

    init(
        title: String,
        hex: Binding<String>,
        clearActionLabel: String? = nil,
        onClear: (() -> Void)? = nil
    ) {
        self.title = title
        self._hex = hex
        self.clearActionLabel = clearActionLabel
        self.onClear = onClear
        let initialHSB = ThemeColorHex.hexToHSB(hex.wrappedValue)
            ?? HSBColor(hue: 215, saturation: 0.49, brightness: 0.23)
        let normalizedHex = ThemeColorHex.hsbToHex(initialHSB)
        self._hsb = State(initialValue: initialHSB)
        self._hexText = State(initialValue: normalizedHex)
    }

    private var currentHex: String {
        ThemeColorHex.hsbToHex(hsb)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Text(title)
                    .font(.subheadline.weight(.medium))

                Spacer(minLength: 8)

                Circle()
                    .fill(Color(hsb: hsb))
                    .frame(width: 22, height: 22)
                    .overlay {
                        Circle()
                            .strokeBorder(Color.primary.opacity(0.22), lineWidth: 1)
                    }

                Text(currentHex)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)

                if let clearActionLabel, let onClear {
                    Button(action: onClear) {
                        Text(clearActionLabel)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    .buttonStyle(.borderless)
                    .font(.subheadline)
                }
            }

            ViewThatFits(in: .horizontal) {
                HStack(alignment: .center, spacing: 18) {
                    ColorRingSBPicker(
                        hsb: hsb,
                        ringSize: 176,
                        ringWidth: 20,
                        innerGap: 8,
                        onHSBChange: updateFromPicker
                    )

                    controlsColumn
                        .frame(minWidth: 220, maxWidth: .infinity)
                }

                VStack(spacing: 12) {
                    ColorRingSBPicker(
                        hsb: hsb,
                        ringSize: 196,
                        ringWidth: 22,
                        innerGap: 8,
                        onHSBChange: updateFromPicker
                    )
                    .frame(maxWidth: .infinity)

                    controlsColumn
                }
            }
        }
        .padding(.vertical, 6)
        .onChange(of: hex) { _, newValue in
            guard let incomingNormalized = ThemeColorHex.normalize(newValue) else { return }
            if incomingNormalized == ThemeColorHex.hsbToHex(hsb) {
                if !isHexFocused && hexText != incomingNormalized {
                    hexText = incomingNormalized
                }
                return
            }
            if let converted = ThemeColorHex.hexToHSB(
                incomingNormalized,
                fallbackHue: hsb.hue,
                fallbackSaturation: hsb.saturation
            ) {
                hsb = converted
                if !isHexFocused {
                    hexText = incomingNormalized
                }
            }
        }
        .onChange(of: isHexFocused) { _, focused in
            if !focused {
                if let validHex = ThemeColorHex.normalize(hexText) {
                    hexText = validHex
                } else {
                    hexText = currentHex
                }
            }
        }
    }

    private var controlsColumn: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Text(L10n.tr("Hex Color"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)

                TextField("#RRGGBB", text: $hexText)
                    .textFieldStyle(.roundedBorder)
                    .font(.subheadline.monospaced())
                    .textInputAutocapitalization(.characters)
                    .autocorrectionDisabled()
                    .focused($isHexFocused)
                    .onChange(of: hexText) { _, typed in
                        guard isHexFocused else { return }
                        applyTypedHex(typed)
                    }
                    .onSubmit {
                        commitHexInput()
                    }
            }

            HSBGradientSlider(
                label: L10n.tr("Hue"),
                valueText: "\(Int(min(max(hsb.hue, 0), 360).rounded()))°",
                fraction: min(max(hsb.hue / 360.0, 0), 1),
                trackColors: [
                    Color(hsb: HSBColor(hue: 0, saturation: 1, brightness: 1)),
                    Color(hsb: HSBColor(hue: 60, saturation: 1, brightness: 1)),
                    Color(hsb: HSBColor(hue: 120, saturation: 1, brightness: 1)),
                    Color(hsb: HSBColor(hue: 180, saturation: 1, brightness: 1)),
                    Color(hsb: HSBColor(hue: 240, saturation: 1, brightness: 1)),
                    Color(hsb: HSBColor(hue: 300, saturation: 1, brightness: 1)),
                    Color(hsb: HSBColor(hue: 360, saturation: 1, brightness: 1)),
                ],
                thumbColor: Color(hsb: HSBColor(hue: hsb.hue, saturation: 1, brightness: 1)),
                onFractionChange: { fraction in
                    updateFromPicker(HSBColor(
                        hue: fraction * 360.0,
                        saturation: hsb.saturation,
                        brightness: hsb.brightness
                    ))
                }
            )

            HSBGradientSlider(
                label: L10n.tr("Saturation"),
                valueText: "\(Int((min(max(hsb.saturation, 0), 1) * 100).rounded()))%",
                fraction: min(max(hsb.saturation, 0), 1),
                trackColors: [
                    Color(hsb: HSBColor(hue: hsb.hue, saturation: 0, brightness: hsb.brightness)),
                    Color(hsb: HSBColor(hue: hsb.hue, saturation: 1, brightness: hsb.brightness)),
                ],
                thumbColor: Color(hsb: hsb),
                onFractionChange: { fraction in
                    updateFromPicker(HSBColor(
                        hue: hsb.hue,
                        saturation: fraction,
                        brightness: hsb.brightness
                    ))
                }
            )

            HSBGradientSlider(
                label: L10n.tr("Brightness"),
                valueText: "\(Int((min(max(hsb.brightness, 0), 1) * 100).rounded()))%",
                fraction: min(max(hsb.brightness, 0), 1),
                trackColors: [
                    Color(hsb: HSBColor(hue: hsb.hue, saturation: hsb.saturation, brightness: 0)),
                    Color(hsb: HSBColor(hue: hsb.hue, saturation: hsb.saturation, brightness: 1)),
                ],
                thumbColor: Color(hsb: hsb),
                onFractionChange: { fraction in
                    updateFromPicker(HSBColor(
                        hue: hsb.hue,
                        saturation: hsb.saturation,
                        brightness: fraction
                    ))
                }
            )
        }
    }

    private func updateFromPicker(_ updated: HSBColor) {
        let clamped = HSBColor(
            hue: min(max(updated.hue.isFinite ? updated.hue : 0, 0), 360),
            saturation: min(max(updated.saturation.isFinite ? updated.saturation : 0, 0), 1),
            brightness: min(max(updated.brightness.isFinite ? updated.brightness : 0, 0), 1)
        )
        hsb = clamped
        let formatted = ThemeColorHex.hsbToHex(clamped)
        if hexText != formatted {
            hexText = formatted
        }
        if hex != formatted {
            hex = formatted
        }
    }

    private func applyTypedHex(_ typed: String) {
        guard let normalized = ThemeColorHex.normalize(typed) else { return }
        if normalized == ThemeColorHex.hsbToHex(hsb) {
            return
        }
        if let parsed = ThemeColorHex.hexToHSB(
            normalized,
            fallbackHue: hsb.hue,
            fallbackSaturation: hsb.saturation
        ) {
            hsb = parsed
            if hex != normalized {
                hex = normalized
            }
        }
    }

    private func commitHexInput() {
        if let normalized = ThemeColorHex.normalize(hexText) {
            applyTypedHex(normalized)
            hexText = normalized
        } else {
            hexText = currentHex
        }
    }
}

private struct ColorRingSBPicker: View {
    enum DragTarget {
        case ring
        case square
    }

    let hsb: HSBColor
    let ringSize: CGFloat
    let ringWidth: CGFloat
    let innerGap: CGFloat
    let onHSBChange: (HSBColor) -> Void

    @State private var dragTarget: DragTarget?

    private var outerRadius: CGFloat { ringSize / 2.0 }
    private var centerRingRadius: CGFloat { outerRadius - ringWidth / 2.0 }
    private var innerRadius: CGFloat { outerRadius - ringWidth }
    private var squareSide: CGFloat {
        max(32, floor((innerRadius - innerGap) * sqrt(2.0)))
    }
    private var squareOrigin: CGPoint {
        let offset = (ringSize - squareSide) / 2.0
        return CGPoint(x: offset, y: offset)
    }

    private static let hueSpectrum: [Color] = stride(from: 0.0, through: 360.0, by: 30.0).map { deg in
        Color(hsb: HSBColor(hue: deg, saturation: 1, brightness: 1))
    }

    var body: some View {
        let center = CGPoint(x: ringSize / 2.0, y: ringSize / 2.0)
        let angleRad = hsb.hue * .pi / 180.0
        let ringThumbPoint = CGPoint(
            x: center.x + centerRingRadius * cos(angleRad),
            y: center.y + centerRingRadius * sin(angleRad)
        )
        let sqRect = CGRect(origin: squareOrigin, size: CGSize(width: squareSide, height: squareSide))
        let sbThumbPoint = CGPoint(
            x: sqRect.minX + CGFloat(min(max(hsb.saturation, 0), 1)) * sqRect.width,
            y: sqRect.minY + (1.0 - CGFloat(min(max(hsb.brightness, 0), 1))) * sqRect.height
        )
        let pureHueColor = Color(hsb: HSBColor(hue: hsb.hue, saturation: 1, brightness: 1))

        ZStack {
            Circle()
                .strokeBorder(
                    AngularGradient(
                        gradient: Gradient(colors: Self.hueSpectrum),
                        center: .center,
                        startAngle: .degrees(0),
                        endAngle: .degrees(360)
                    ),
                    lineWidth: ringWidth
                )
                .frame(width: ringSize, height: ringSize)
                .overlay {
                    Circle()
                        .strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.75)
                        .frame(width: ringSize, height: ringSize)
                }
                .overlay {
                    Circle()
                        .strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.75)
                        .frame(width: innerRadius * 2.0, height: innerRadius * 2.0)
                }

            ZStack {
                LinearGradient(
                    colors: [.white, pureHueColor],
                    startPoint: .leading,
                    endPoint: .trailing
                )
                LinearGradient(
                    colors: [.clear, .black],
                    startPoint: .top,
                    endPoint: .bottom
                )
            }
            .frame(width: squareSide, height: squareSide)
            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.22), lineWidth: 1)
            }

            pickerThumb(fill: pureHueColor, diameter: ringWidth * 0.85)
                .position(ringThumbPoint)

            pickerThumb(fill: Color(hsb: hsb), diameter: 16)
                .position(sbThumbPoint)
        }
        .frame(width: ringSize, height: ringSize)
        .contentShape(Rectangle())
        .highPriorityGesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    if dragTarget == nil {
                        let dx = value.startLocation.x - center.x
                        let dy = value.startLocation.y - center.y
                        let distance = hypot(dx, dy)
                        dragTarget = distance >= (innerRadius - 4.0) ? .ring : .square
                    }
                    switch dragTarget {
                    case .ring:
                        let dx = value.location.x - center.x
                        let dy = value.location.y - center.y
                        var deg = atan2(dy, dx) * 180.0 / .pi
                        if deg < 0 { deg += 360.0 }
                        onHSBChange(HSBColor(hue: deg, saturation: hsb.saturation, brightness: hsb.brightness))
                    case .square:
                        let sat = Double(min(max((value.location.x - sqRect.minX) / sqRect.width, 0), 1))
                        let bri = Double(min(max(1.0 - (value.location.y - sqRect.minY) / sqRect.height, 0), 1))
                        onHSBChange(HSBColor(hue: hsb.hue, saturation: sat, brightness: bri))
                    case nil:
                        break
                    }
                }
                .onEnded { _ in
                    dragTarget = nil
                }
        )
    }

    private func pickerThumb(fill: Color, diameter: CGFloat) -> some View {
        Circle()
            .fill(fill)
            .frame(width: diameter, height: diameter)
            .overlay {
                Circle()
                    .strokeBorder(.white, lineWidth: 2)
            }
            .overlay {
                Circle()
                    .strokeBorder(Color.black.opacity(0.45), lineWidth: 0.75)
            }
            .shadow(color: .black.opacity(0.25), radius: 2, y: 1)
    }
}

private struct HSBGradientSlider: View {
    let label: String
    let valueText: String
    let fraction: Double
    let trackColors: [Color]
    let thumbColor: Color
    let onFractionChange: (Double) -> Void

    private let trackHeight: CGFloat = 14
    private let thumbDiameter: CGFloat = 22
    private let hitHeight: CGFloat = 28

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(label)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Text(valueText)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            GeometryReader { proxy in
                let usableWidth = max(1, proxy.size.width - thumbDiameter)
                let clampedFraction = CGFloat(min(max(fraction, 0), 1))
                let thumbCenterX = (thumbDiameter / 2.0) + clampedFraction * usableWidth

                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(
                            LinearGradient(
                                colors: trackColors,
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                        )
                        .frame(height: trackHeight)
                        .overlay {
                            Capsule()
                                .strokeBorder(Color.primary.opacity(0.18), lineWidth: 0.75)
                        }

                    Circle()
                        .fill(thumbColor)
                        .frame(width: thumbDiameter, height: thumbDiameter)
                        .overlay {
                            Circle()
                                .strokeBorder(.white, lineWidth: 2)
                        }
                        .overlay {
                            Circle()
                                .strokeBorder(Color.black.opacity(0.4), lineWidth: 0.75)
                        }
                        .shadow(color: .black.opacity(0.22), radius: 2, y: 1)
                        .position(x: thumbCenterX, y: hitHeight / 2.0)
                }
                .frame(height: hitHeight)
                .contentShape(Rectangle())
                .highPriorityGesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            let raw = (value.location.x - (thumbDiameter / 2.0)) / usableWidth
                            onFractionChange(Double(min(max(raw, 0), 1)))
                        }
                )
            }
            .frame(height: hitHeight)
            .accessibilityRepresentation {
                Slider(
                    value: Binding(
                        get: { fraction },
                        set: { onFractionChange(min(max($0, 0), 1)) }
                    ),
                    in: 0...1
                ) {
                    Text(label)
                }
            }
        }
    }
}
