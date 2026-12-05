import CCXCore
import SwiftUI

struct KeycapComboView: View {
    let combo: HotKeyCombo

    var body: some View {
        HStack(spacing: 4) {
            ForEach(Array(combo.tokens.enumerated()), id: \.offset) { _, token in
                Text(token)
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                    .foregroundStyle(.primary)
                    .padding(.horizontal, token.count > 1 ? 6 : 0)
                    .frame(minWidth: 24, minHeight: 24)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(Color.primary.opacity(0.06))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.14), lineWidth: 1)
                    )
            }
        }
    }
}

/// Appearance-adaptive CCX brand icon backed by `BrandIcon.imageset`.
struct CCXBrandIcon: View {
    let size: CGFloat

    var body: some View {
        Image("BrandIcon")
            .resizable()
            .interpolation(.high)
            .aspectRatio(contentMode: .fit)
            .frame(width: size, height: size)
    }
}

/// Luminous Apple-calibrated accent pairs shared across Popover, Settings, and Setup Guide.
enum CCXBadgePalette: Sendable {
    case blue
    case indigo
    case red
    case orange
    case green
    case teal
    case pink

    var topColor: Color {
        switch self {
        case .blue: Color(red: 0.22, green: 0.66, blue: 1.00)
        case .indigo: Color(red: 0.56, green: 0.44, blue: 1.00)
        case .red: Color(red: 1.00, green: 0.38, blue: 0.34)
        case .orange: Color(red: 1.00, green: 0.66, blue: 0.18)
        case .green: Color(red: 0.24, green: 0.84, blue: 0.46)
        case .teal: Color(red: 0.18, green: 0.82, blue: 0.86)
        case .pink: Color(red: 1.00, green: 0.36, blue: 0.60)
        }
    }

    var bottomColor: Color {
        switch self {
        case .blue: Color(red: 0.04, green: 0.45, blue: 0.98)
        case .indigo: Color(red: 0.36, green: 0.28, blue: 0.92)
        case .red: Color(red: 0.92, green: 0.16, blue: 0.24)
        case .orange: Color(red: 0.96, green: 0.44, blue: 0.06)
        case .green: Color(red: 0.10, green: 0.68, blue: 0.32)
        case .teal: Color(red: 0.04, green: 0.62, blue: 0.78)
        case .pink: Color(red: 0.90, green: 0.16, blue: 0.44)
        }
    }

    var accentColor: Color {
        switch self {
        case .blue: Color(red: 0.06, green: 0.47, blue: 0.98)
        case .indigo: Color(red: 0.40, green: 0.31, blue: 0.94)
        case .red: Color(red: 0.94, green: 0.20, blue: 0.26)
        case .orange: Color(red: 0.96, green: 0.48, blue: 0.08)
        case .green: Color(red: 0.12, green: 0.70, blue: 0.34)
        case .teal: Color(red: 0.06, green: 0.65, blue: 0.80)
        case .pink: Color(red: 0.92, green: 0.20, blue: 0.48)
        }
    }

    func labelColor(for colorScheme: ColorScheme) -> Color {
        switch colorScheme {
        case .dark:
            switch self {
            case .blue: Color(red: 0.38, green: 0.74, blue: 1.00)
            case .indigo: Color(red: 0.66, green: 0.56, blue: 1.00)
            case .red: Color(red: 1.00, green: 0.44, blue: 0.42)
            case .orange: Color(red: 1.00, green: 0.70, blue: 0.26)
            case .green: Color(red: 0.30, green: 0.86, blue: 0.50)
            case .teal: Color(red: 0.26, green: 0.84, blue: 0.90)
            case .pink: Color(red: 1.00, green: 0.44, blue: 0.68)
            }
        default:
            accentColor
        }
    }
}

/// Crisp Apple System Settings–style saturated gradient rounded-square icon tile.
struct CCXIconBadge: View {
    let symbol: String
    let palette: CCXBadgePalette
    var size: CGFloat = 24
    var cornerRadius: CGFloat = 6.5
    var symbolSize: CGFloat = 12
    var isHighlighted = false

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: symbolSize, weight: .semibold))
            .foregroundStyle(.white)
            .shadow(color: .black.opacity(0.14), radius: 0.75, y: 0.5)
            .frame(width: size, height: size)
            .background(
                LinearGradient(
                    colors: [palette.topColor, palette.bottomColor],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                ),
                in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(.white.opacity(isHighlighted ? 0.38 : 0.24), lineWidth: 0.75)
            )
            .shadow(
                color: palette.accentColor.opacity(isHighlighted ? 0.42 : 0.26),
                radius: isHighlighted ? 4.5 : 2.5,
                y: 1.5
            )
    }
}

/// Green check / orange warning label for a permission state (shared with Settings).
struct PermissionBadge: View {
    let granted: Bool
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Label(
            granted ? CCXL10n.text("Granted", zh: "已授权") : CCXL10n.text("Not Granted", zh: "未授权"),
            systemImage: granted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
        )
        .labelStyle(.titleAndIcon)
        .font(.caption.weight(.medium))
        .foregroundStyle(
            granted
                ? CCXBadgePalette.green.labelColor(for: colorScheme)
                : CCXBadgePalette.orange.labelColor(for: colorScheme)
        )
        .fixedSize()
    }
}
