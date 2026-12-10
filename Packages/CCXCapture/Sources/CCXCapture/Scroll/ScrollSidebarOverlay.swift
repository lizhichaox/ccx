import CoreGraphics

/// Keeps stationary sidebar artwork through the first viewport and extends its background below it.
struct ScrollSidebarOverlay {
    let x: Int
    let firstSeam: Int
    let usableBottom: Int
    let fill: CGImage
    let artwork: CGImage

    init?(frame: ScrollFrameBuffer, x: Int, width: Int, stickyTop: Int, firstSeam: Int, usableBottom: Int) {
        let height = usableBottom - firstSeam
        guard height > 0,
              let fill = ScrollImageStitcher.makeSidebarFillStrip(from: frame, xStart: x, stripWidth: width,
                                                                  yStart: stickyTop, yEnd: usableBottom),
              let rows = frame.cropCGImage(yStart: 0, height: frame.height),
              let section = rows.cropping(to: CGRect(x: x, y: firstSeam, width: width, height: height)),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: frame.resolvedColorSpace(), bitmapInfo: ScrollFrameBuffer.canonicalBitmapInfo.rawValue)
        else { return nil }
        // Detach the narrow patch so the cropped image cannot retain the entire seed frame.
        context.draw(section, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let artwork = context.makeImage() else { return nil }
        self.artwork = artwork
        self.fill = fill
        self.x = x
        self.firstSeam = firstSeam
        self.usableBottom = usableBottom
    }

    func draw(in context: CGContext, totalHeight: Int, stickyBottom: Int) {
        context.draw(artwork, in: CGRect(x: x, y: totalHeight - usableBottom, width: artwork.width,
                                         height: usableBottom - firstSeam))
        let fillHeight = totalHeight - stickyBottom - usableBottom
        if fillHeight > 0 {
            context.draw(fill, in: CGRect(x: x, y: stickyBottom, width: fill.width, height: fillHeight))
        }
    }
}
