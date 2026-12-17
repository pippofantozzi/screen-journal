import AppKit
import JournalCore

/// Her marks as drawn: live on the overlay while she talks, and onto the frame an agent reads.
enum ShowInk {
    static let color = CGColor(red: 1, green: 0.231, blue: 0.188, alpha: 1)
    static let width: CGFloat = 4
    /// A light edge under the ink, so red reads on red.
    static let halo = CGColor(gray: 1, alpha: 0.85)
    static let haloWidth: CGFloat = 7
    static let pinRadius: CGFloat = 13

    /// A smooth line through the pointer's path; a pin is a ring around its spot. `scale` is pixels per point.
    static func path(of mark: Show.Mark, scale: CGFloat = 1, placing place: (CGPoint) -> CGPoint = { $0 }) -> CGPath {
        let path = CGMutablePath()
        let points = mark.points.map(place)
        guard let first = points.first, let last = points.last else { return path }
        if mark.isPin {
            let radius = pinRadius * scale
            path.addEllipse(in: CGRect(x: first.x - radius, y: first.y - radius, width: radius * 2, height: radius * 2))
            return path
        }
        path.move(to: first)
        for (previous, next) in zip(points, points.dropFirst()) {
            path.addQuadCurve(to: CGPoint(x: (previous.x + next.x) / 2, y: (previous.y + next.y) / 2), control: previous)
        }
        path.addLine(to: last)
        return path
    }

    /// The part of a display shot that `crop` covers, with the marks drawn where she made them.
    static func frame(of shot: DisplayShot, crop: CGRect, marks: [Show.Mark]) -> CGImage? {
        let scale = CGFloat(shot.image.width) / shot.bounds.width
        let pixels = CGRect(
            x: (crop.minX - shot.bounds.minX) * scale, y: (crop.minY - shot.bounds.minY) * scale,
            width: crop.width * scale, height: crop.height * scale
        ).integral
        guard let cropped = shot.image.cropping(to: pixels),
              let context = CGContext(
                  data: nil, width: cropped.width, height: cropped.height, bitsPerComponent: 8, bytesPerRow: 0,
                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
              )
        else { return nil }
        let height = CGFloat(cropped.height)
        context.draw(cropped, in: CGRect(x: 0, y: 0, width: cropped.width, height: cropped.height))
        context.setLineCap(.round)
        context.setLineJoin(.round)
        for (color, width) in [(halo, haloWidth), (color, width)] {
            context.setStrokeColor(color)
            context.setLineWidth(width * scale)
            for mark in marks {
                // The window server counts down from the top; a bitmap counts up from the bottom.
                context.addPath(path(of: mark, scale: scale) { point in
                    CGPoint(x: (point.x - crop.minX) * scale, y: height - (point.y - crop.minY) * scale)
                })
            }
            context.strokePath()
        }
        return context.makeImage()
    }
}
