import MapKit
import UIKit

/// The text on a share image.
struct AtlasShareCaption: Equatable {
    let kicker: String
    let title: String
    let stats: String
    let detail: String
}

/// A place's share image: the real map under dark translucent "Dusk" fog, with the areas
/// uncovered showing through and a caption along the bottom. Admin-mode prototype.
enum AtlasShareCard {
    /// 4:5, drawn at `scale` to 1080 × 1350 pixels.
    static let size = CGSize(width: 540, height: 675)
    static let scale: CGFloat = 2

    // MARK: Caption

    static func caption(for place: AtlasPlace, locale: Locale = .current,
                        timeZone: TimeZone = .current) -> AtlasShareCaption {
        let stats = "\(AtlasFormat.areas(place.areaCount, locale: locale)) · "
            + "\(AtlasFormat.squareKilometers(place.squareKilometers, locale: locale)) uncovered"
        var detail: [String] = []
        if place.stateCount > 0 {
            detail.append("\(place.stateCount) \(place.stateCount == 1 ? "state" : "states")")
        }
        if place.cityCount > 0 {
            detail.append("\(place.cityCount) \(place.cityCount == 1 ? "city" : "cities")")
        }
        if let first = place.firstVisit {
            var style = Date.FormatStyle(locale: locale, timeZone: timeZone)
            style = style.month(.abbreviated).year()
            detail.append("since \(first.formatted(style))")
        }
        return AtlasShareCaption(kicker: place.level.kicker, title: place.name, stats: stats,
                                 detail: detail.joined(separator: " · "))
    }

    // MARK: Framing

    /// The part of the image's height the place is fitted into: below the wordmark and
    /// above the caption.
    static let contentTop = 0.08
    static let contentBottom = 0.74

    /// Smallest ground width a share image shows, so a state card reads as a state even
    /// when one town in it was visited. Borders are not drawn, so this is only a guess at
    /// a useful frame.
    static func minimumMeters(for level: AtlasLevel) -> Double {
        switch level {
        case .cities:    3_000
        case .states:    300_000
        case .countries: 1_500_000
        }
    }

    /// The 4:5 map rectangle to photograph for a place with these cells.
    static func mapRect(for cells: [CellID], level: AtlasLevel) -> MKMapRect {
        let box = AtlasGeometry.boundingMapRect(of: AtlasGeometry.mapPoints(for: cells))
        guard !box.isNull else { return .world }
        let latitude = MKMapPoint(x: 0, y: box.midY).coordinate.latitude
        let minimum = minimumMeters(for: level) * MKMapPointsPerMeterAtLatitude(latitude)
        let padding = 1.24
        let contentAspect = Double(size.width) / (Double(size.height) * (contentBottom - contentTop))
        let aspect = Double(size.height / size.width)
        let world = MKMapSize.world
        let width = min(max(max(box.width, minimum) * padding,
                            max(box.height, minimum) * padding * contentAspect),
                        world.height / aspect)
        let height = width * aspect
        let y = box.midY - height * (contentTop + contentBottom) / 2
        return MKMapRect(x: box.midX - width / 2, y: min(max(y, 0), world.height - height),
                         width: width, height: height)
    }

    // MARK: Image

    /// Photographs the map and draws the card over it. Needs the network for map tiles.
    /// The drawing runs on the main actor: about a tenth of a second for a few thousand
    /// cells, longer for a very large place.
    static func image(for place: AtlasPlace, cells: [CellID]) async throws -> UIImage {
        let options = MKMapSnapshotter.Options()
        options.mapRect = mapRect(for: cells, level: place.level)
        options.size = size
        // Always the light map: the dark fog is the contrast.
        options.traitCollection = UITraitCollection { traits in
            traits.userInterfaceStyle = .light
            traits.displayScale = scale
        }
        let configuration = MKStandardMapConfiguration()
        configuration.pointOfInterestFilter = .excludingAll
        options.preferredConfiguration = configuration
        let snapshot = try await MKMapSnapshotter(options: options).start()

        var cellSize: CGFloat = 0
        if let first = cells.first {
            let bounds = GridMath.bounds(for: first)
            let a = snapshot.point(for: bounds.min), b = snapshot.point(for: bounds.max)
            cellSize = max(abs(b.x - a.x), abs(b.y - a.y))
        }
        return render(map: snapshot.image,
                      cellPoints: cells.map { snapshot.point(for: GridMath.center(for: $0)) },
                      cellSize: cellSize, caption: caption(for: place))
    }

    /// Draws the fog, clearings and caption over `map`.
    ///
    /// - Parameters:
    ///   - cellPoints: centres of the place's cells in the image's points.
    ///   - cellSize: side of one cell in the image's points.
    static func render(map: UIImage?, cellPoints: [CGPoint], cellSize: CGFloat,
                       caption: AtlasShareCaption) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format).image { renderer in
            let context = renderer.cgContext
            let bounds = CGRect(origin: .zero, size: size)
            if let map {
                map.draw(in: bounds)
            } else {
                context.setFillColor(UIColor(red: 0.667, green: 0.827, blue: 0.875, alpha: 1).cgColor)
                context.fill(bounds)
            }
            drawFog(over: cellPoints, cellSize: cellSize, in: bounds, context: context)
            draw(caption, in: bounds, context: context)
        }
    }

    // MARK: Fog

    static let fogColor = UIColor(red: 38 / 255, green: 44 / 255, blue: 62 / 255, alpha: 0.78)
    private static let cloudColor: (red: Double, green: Double, blue: Double) = (120, 135, 175)

    /// Below this cell size the image is a region seen from far away: clearings get a larger
    /// floor and a halo, so each visited town glows through the fog.
    static let regionalCellSize: CGFloat = 0.5
    static let minimumRadius: CGFloat = 3.5
    static let regionalMinimumRadius: CGFloat = 6.25
    static let haloRadius: CGFloat = 23

    /// The radius of the clearing around one cell: fully clear over its inner half.
    static func clearingRadius(cellSize: CGFloat) -> CGFloat {
        max(cellSize * 0.9, cellSize < regionalCellSize ? regionalMinimumRadius : minimumRadius) * 1.6
    }

    private struct Bucket: Hashable {
        let x: Int
        let y: Int
    }

    /// One point per `spacing` square: cells that land on the same spot are drawn once.
    private static func distinct(_ points: [CGPoint], spacing: CGFloat, within rect: CGRect) -> [CGPoint] {
        var seen = Set<Bucket>()
        return points.filter {
            rect.contains($0)
                && seen.insert(Bucket(x: Int(($0.x / spacing).rounded()), y: Int(($0.y / spacing).rounded()))).inserted
        }
    }

    private static func drawFog(over points: [CGPoint], cellSize: CGFloat, in bounds: CGRect,
                                context: CGContext) {
        context.saveGState()
        defer { context.restoreGState() }
        // The clearings erase the fog only, not the map under it.
        context.beginTransparencyLayer(auxiliaryInfo: nil)
        defer { context.endTransparencyLayer() }

        context.setFillColor(fogColor.cgColor)
        context.fill(bounds)
        drawClouds(in: bounds, context: context)

        let space = CGColorSpaceCreateDeviceRGB()
        func gradient(alpha: CGFloat, solidTo: CGFloat) -> CGGradient? {
            let colors = [UIColor.black.withAlphaComponent(alpha).cgColor,
                          UIColor.black.withAlphaComponent(alpha).cgColor, UIColor.clear.cgColor]
            return CGGradient(colorsSpace: space, colors: colors as CFArray, locations: [0, solidTo, 1])
        }
        func erase(_ centres: [CGPoint], radius: CGFloat, gradient: CGGradient?) {
            guard let gradient else { return }
            for centre in centres {
                context.drawRadialGradient(gradient, startCenter: centre, startRadius: 0,
                                           endCenter: centre, endRadius: radius, options: [])
            }
        }

        context.setBlendMode(.destinationOut)
        if cellSize < regionalCellSize {
            erase(distinct(points, spacing: 3, within: bounds.insetBy(dx: -haloRadius, dy: -haloRadius)),
                  radius: haloRadius, gradient: gradient(alpha: 0.3, solidTo: 0))
        }
        let radius = clearingRadius(cellSize: cellSize)
        erase(distinct(points, spacing: 0.5, within: bounds.insetBy(dx: -radius, dy: -radius)),
              radius: radius, gradient: gradient(alpha: 1, solidTo: 0.5))
        context.setBlendMode(.normal)
    }

    private static func drawClouds(in bounds: CGRect, context: CGContext) {
        guard let clouds else { return }
        context.saveGState()
        context.interpolationQuality = .high
        context.draw(clouds, in: bounds)
        context.restoreGState()
    }

    /// Soft lighter patches for the fog: three octaves of smooth value noise, the same on
    /// every image. Computed at a tenth of the image's pixels and stretched; stretching a
    /// lattice of a few random pixels instead leaves a faint grid.
    private static let clouds: CGImage? = {
        let width = 108, height = 135
        var seed: UInt64 = 0xD05C
        func random() -> Double {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Double(seed >> 11) / Double(1 << 53)
        }
        var clear = [Double](repeating: 1, count: width * height)
        for (columns, strength) in [(5, 0.20), (11, 0.14), (23, 0.10)] {
            let rows = Int((Double(columns) * 1.25).rounded())
            let stride = columns + 1
            let lattice = (0..<(stride * (rows + 1))).map { _ in random() }
            for y in 0..<height {
                let fy = Double(y) / Double(height) * Double(rows)
                let y0 = min(Int(fy), rows - 1)
                let ty = fy - Double(y0), sy = ty * ty * (3 - 2 * ty)
                for x in 0..<width {
                    let fx = Double(x) / Double(width) * Double(columns)
                    let x0 = min(Int(fx), columns - 1)
                    let tx = fx - Double(x0), sx = tx * tx * (3 - 2 * tx)
                    let top    = lattice[y0 * stride + x0] * (1 - sx) + lattice[y0 * stride + x0 + 1] * sx
                    let bottom = lattice[(y0 + 1) * stride + x0] * (1 - sx) + lattice[(y0 + 1) * stride + x0 + 1] * sx
                    clear[y * width + x] *= 1 - strength * (top * (1 - sy) + bottom * sy)
                }
            }
        }
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        for index in 0..<(width * height) {
            let coverage = 1 - clear[index]   // premultiplied
            pixels[index * 4]     = UInt8(cloudColor.red * coverage)
            pixels[index * 4 + 1] = UInt8(cloudColor.green * coverage)
            pixels[index * 4 + 2] = UInt8(cloudColor.blue * coverage)
            pixels[index * 4 + 3] = UInt8(coverage * 255)
        }
        return pixels.withUnsafeMutableBytes { buffer in
            CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                      bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.makeImage()
        }
    }()

    // MARK: Caption

    private static func draw(_ caption: AtlasShareCaption, in bounds: CGRect, context: CGContext) {
        // A scrim under the text, fading up into the fog.
        let scrimHeight: CGFloat = 210
        let scrim = { (alpha: CGFloat) in UIColor(red: 8 / 255, green: 10 / 255, blue: 18 / 255, alpha: alpha).cgColor }
        if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                                     colors: [scrim(0), scrim(0.72), scrim(0.92)] as CFArray,
                                     locations: [0, 0.55, 1]) {
            context.drawLinearGradient(gradient, start: CGPoint(x: 0, y: bounds.maxY - scrimHeight),
                                       end: CGPoint(x: 0, y: bounds.maxY), options: [])
        }

        let left: CGFloat = 32
        let width = bounds.width - 2 * left
        func text(_ string: String, font: UIFont, alpha: CGFloat = 1, kern: CGFloat = 0) -> NSAttributedString {
            NSAttributedString(string: string, attributes: [
                .font: font, .kern: kern, .foregroundColor: UIColor.white.withAlphaComponent(alpha),
            ])
        }
        func draw(_ string: NSAttributedString, font: UIFont, baseline: CGFloat, trailing: Bool = false) {
            let x = trailing ? bounds.maxX - left - string.size().width : left
            string.draw(at: CGPoint(x: x, y: baseline - font.ascender))
        }

        let kickerFont = UIFont.systemFont(ofSize: 13, weight: .bold)
        draw(text(caption.kicker, font: kickerFont, alpha: 0.75, kern: 2.5), font: kickerFont,
             baseline: bounds.maxY - 134)

        // A long name shrinks to fit the width.
        var titleFont = UIFont.systemFont(ofSize: 48, weight: .heavy)
        while titleFont.pointSize > 22, text(caption.title, font: titleFont).size().width > width {
            titleFont = UIFont.systemFont(ofSize: titleFont.pointSize - 2, weight: .heavy)
        }
        draw(text(caption.title, font: titleFont), font: titleFont, baseline: bounds.maxY - 86)

        let statsFont = UIFont.systemFont(ofSize: 20, weight: .semibold)
        draw(text(caption.stats, font: statsFont), font: statsFont, baseline: bounds.maxY - 55)

        let detailFont = UIFont.systemFont(ofSize: 15, weight: .medium)
        draw(text(caption.detail, font: detailFont, alpha: 0.75), font: detailFont, baseline: bounds.maxY - 31)

        let markFont = UIFont.systemFont(ofSize: 12, weight: .bold)
        draw(text("FOG OF WALK", font: markFont, alpha: 0.9), font: markFont, baseline: 38, trailing: true)
    }

    // MARK: File

    /// Writes the image where the share sheet can read it, named after the place.
    static func write(_ image: UIImage, named name: String) -> URL? {
        guard let data = image.jpegData(compressionQuality: 0.9) else { return nil }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AtlasShare", isDirectory: true)
        let safeName = name.components(separatedBy: CharacterSet(charactersIn: "/:\\")).joined(separator: " ")
        let url = directory.appendingPathComponent("\(safeName) - Fog of Walk.jpg")
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
            return url
        } catch {
            return nil
        }
    }
}
