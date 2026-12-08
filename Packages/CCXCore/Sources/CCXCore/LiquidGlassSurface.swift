import AppKit
import SwiftUI

/// Progressive Liquid Glass (`macOS 26+`) and `NSVisualEffectView` (`macOS 15`) surface factory
/// shared across floating toolbars, HUDs, pills, and cheat sheets.
@MainActor
public enum CCXLiquidGlassSurface {
    /// Creates a rounded glass background view (`NSGlassEffectView` on macOS 26+ with continuous
    /// corner clipping to prevent rectangular WindowServer shadow bleed, or `NSVisualEffectView`
    /// on macOS 15).
    ///
    /// When `contentView` is supplied, it is attached as `NSGlassEffectView.contentView` on macOS
    /// 26+ or constrained edge-to-edge inside the fallback `NSVisualEffectView` on macOS 15.
    public static func makeBackgroundView(
        cornerRadius: CGFloat,
        frame: CGRect = .zero,
        fallbackMaterial: NSVisualEffectView.Material = .hudWindow,
        blendingMode: NSVisualEffectView.BlendingMode = .behindWindow,
        fallbackBorderColor: NSColor? = NSColor.white.withAlphaComponent(0.14),
        fallbackBorderWidth: CGFloat = 1,
        tintColor: NSColor? = nil,
        contentView: NSView? = nil
    ) -> NSView {
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView(frame: frame)
            let scrimColor = darkSmokedScrimColor(for: tintColor)
            // On macOS 26+, `.regular` glass applies a bright adaptive diffuse veil over light
            // backdrops and non-key floating panels, washing dark smoked HUDs out to pale gray.
            // Use `.clear` glass paired with a smoked dark scrim inside `contentView` so real
            // Liquid Glass refraction and specular edges stay crisp across white, colorful, and
            // dark backdrops alike.
            glass.style = scrimColor != nil ? .clear : .regular
            glass.cornerRadius = cornerRadius
            if let tintColor {
                glass.tintColor = tintColor
            }
            // Clip the backing layer to a continuous rounded silhouette so Liquid Glass
            // backdrop/SDF layers cannot leak alpha into square corners and produce
            // rectangular WindowServer shadow/edge artifacts on borderless floating panels.
            glass.wantsLayer = true
            glass.layer?.cornerRadius = cornerRadius
            glass.layer?.cornerCurve = .continuous
            glass.layer?.masksToBounds = true
            if let contentView {
                if let scrimColor {
                    contentView.wantsLayer = true
                    contentView.layer?.backgroundColor = scrimColor.cgColor
                    contentView.layer?.cornerRadius = cornerRadius
                    contentView.layer?.cornerCurve = .continuous
                    contentView.layer?.masksToBounds = true
                }
                glass.contentView = contentView
            }
            return glass
        }

        let effect = NSVisualEffectView(frame: frame)
        effect.material = fallbackMaterial
        effect.blendingMode = blendingMode
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = cornerRadius
        effect.layer?.cornerCurve = .continuous
        effect.layer?.masksToBounds = true
        if let fallbackBorderColor, fallbackBorderWidth > 0 {
            effect.layer?.borderWidth = fallbackBorderWidth
            effect.layer?.borderColor = fallbackBorderColor.cgColor
        }
        if let contentView {
            contentView.translatesAutoresizingMaskIntoConstraints = false
            effect.addSubview(contentView)
            NSLayoutConstraint.activate([
                contentView.leadingAnchor.constraint(equalTo: effect.leadingAnchor),
                contentView.trailingAnchor.constraint(equalTo: effect.trailingAnchor),
                contentView.topAnchor.constraint(equalTo: effect.topAnchor),
                contentView.bottomAnchor.constraint(equalTo: effect.bottomAnchor),
            ])
        }
        return effect
    }

    /// Updates the continuous corner radius of a glass or visual-effect surface created by
    /// `makeBackgroundView(...)`.
    public static func updateCornerRadius(_ cornerRadius: CGFloat, on surfaceView: NSView) {
        if #available(macOS 26.0, *), let glass = surfaceView as? NSGlassEffectView {
            glass.cornerRadius = cornerRadius
            if let contentLayer = glass.contentView?.layer, contentLayer.backgroundColor != nil {
                contentLayer.cornerRadius = cornerRadius
                contentLayer.cornerCurve = .continuous
                contentLayer.masksToBounds = true
            }
        }
        surfaceView.wantsLayer = true
        surfaceView.layer?.cornerRadius = cornerRadius
        surfaceView.layer?.cornerCurve = .continuous
        surfaceView.layer?.masksToBounds = true
    }

    private static func darkSmokedScrimColor(for tintColor: NSColor?) -> NSColor? {
        guard let tintColor, let srgb = tintColor.usingColorSpace(.sRGB) else { return nil }
        let luminance = 0.2126 * srgb.redComponent
            + 0.7152 * srgb.greenComponent
            + 0.0722 * srgb.blueComponent
        guard luminance <= 0.35, srgb.alphaComponent >= 0.3 else { return nil }
        let scrimAlpha = min(max(srgb.alphaComponent * 0.86, 0.56), 0.76)
        return srgb.withAlphaComponent(scrimAlpha)
    }

    /// Creates a centered 1pt vertical hairline divider suitable for horizontal toolbars and HUDs.
    public static func makeHairlineDivider(
        height: CGFloat = 18,
        wrapperWidth: CGFloat = 9,
        wrapperHeight: CGFloat? = nil,
        color: NSColor = NSColor.white.withAlphaComponent(0.18)
    ) -> NSView {
        let clampedHeight = max(1, height)
        let effectiveWrapperHeight = max(clampedHeight, wrapperHeight ?? (clampedHeight + 2))

        let wrapper = NSView()
        wrapper.translatesAutoresizingMaskIntoConstraints = false

        let line = NSView()
        line.wantsLayer = true
        line.layer?.backgroundColor = color.cgColor
        line.translatesAutoresizingMaskIntoConstraints = false
        wrapper.addSubview(line)

        NSLayoutConstraint.activate([
            wrapper.widthAnchor.constraint(equalToConstant: max(1, wrapperWidth)),
            wrapper.heightAnchor.constraint(equalToConstant: effectiveWrapperHeight),
            line.centerXAnchor.constraint(equalTo: wrapper.centerXAnchor),
            line.centerYAnchor.constraint(equalTo: wrapper.centerYAnchor),
            line.widthAnchor.constraint(equalToConstant: 1),
            line.heightAnchor.constraint(equalToConstant: clampedHeight),
        ])
        return wrapper
    }
}

public extension View {
    /// Applies a rounded Liquid Glass surface on macOS 26+ and a translucent `.ultraThinMaterial`
    /// fallback (with optional tint and subtle border) on macOS 15.
    @ViewBuilder
    func ccxGlassSurface(
        cornerRadius: CGFloat = 14,
        fallbackTint: Color = .clear,
        borderColor: Color = Color.primary.opacity(0.10)
    ) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        if #available(macOS 26.0, *) {
            self
                .glassEffect(.regular, in: shape)
                .overlay(
                    shape
                        .strokeBorder(borderColor, lineWidth: borderColor == .clear ? 0 : 1)
                        .allowsHitTesting(false)
                )
                .clipShape(shape)
        } else {
            self
                .background(fallbackTint, in: shape)
                .background(.ultraThinMaterial, in: shape)
                .overlay(
                    shape
                        .strokeBorder(borderColor, lineWidth: borderColor == .clear ? 0 : 1)
                        .allowsHitTesting(false)
                )
                .clipShape(shape)
        }
    }
}
