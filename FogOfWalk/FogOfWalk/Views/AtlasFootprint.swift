import MapKit
import UIKit

// MARK: - AtlasGeometry

enum AtlasGeometry {
    /// Cell centres as map points. A place straddling the date line is shifted to one side
    /// of it, so its points stay together.
    static func mapPoints(for cells: [CellID]) -> [MKMapPoint] {
        var points = cells.map { MKMapPoint(GridMath.center(for: $0)) }
        guard let minX = points.map(\.x).min(), let maxX = points.map(\.x).max() else { return [] }
        let world = MKMapSize.world.width
        if maxX - minX > world / 2 {
            for index in points.indices where points[index].x < world / 2 {
                points[index].x += world
            }
        }
        return points
    }

    /// The smallest rectangle holding `points`; null when there are none.
    static func boundingMapRect(of points: [MKMapPoint]) -> MKMapRect {
        guard let first = points.first else { return .null }
        var minX = first.x, maxX = first.x, minY = first.y, maxY = first.y
        for point in points {
            minX = min(minX, point.x)
            maxX = max(maxX, point.x)
            minY = min(minY, point.y)
            maxY = max(maxY, point.y)
        }
        return MKMapRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }
}

// MARK: - AtlasPalette

enum AtlasPalette {
    static func fog(isDark: Bool) -> UIColor {
        isDark ? UIColor(red: 0.227, green: 0.239, blue: 0.275, alpha: 1)   // #3A3D46
               : UIColor(red: 0.663, green: 0.682, blue: 0.725, alpha: 1)   // #A9AEB9
    }

    static func color(for kind: AtlasCellKind, isDark: Bool) -> UIColor {
        switch kind {
        case .before:
            isDark ? UIColor(red: 0.788, green: 0.800, blue: 0.827, alpha: 1) : .white   // #C9CCD3
        case .visitedAgain:
            isDark ? UIColor(red: 0.298, green: 0.553, blue: 1, alpha: 1)       // #4C8DFF
                   : UIColor(red: 0.204, green: 0.471, blue: 0.965, alpha: 1)   // #3478F6
        case .new:
            isDark ? UIColor(red: 1, green: 0.839, blue: 0.039, alpha: 1)       // #FFD60A
                   : UIColor(red: 0.851, green: 0.604, blue: 0, alpha: 1)       // #D99A00
        }
    }

    static func dynamicColor(for kind: AtlasCellKind) -> UIColor {
        UIColor { color(for: kind, isDark: $0.userInterfaceStyle == .dark) }
    }
}

// MARK: - AtlasFootprint

/// A place card's thumbnail: every cell of the place in its true relative position, on fog.
/// Once the map behind it has loaded, the fog is the share image's Dusk fog over that map.
enum AtlasFootprint {
    static let size = CGSize(width: 160, height: 120)

    /// A place smaller than this many cells across is not enlarged further, so a single
    /// cell stays a dot.
    static let minimumCellsAcross = 24.0
    /// Smallest drawn cell side in points.
    static let minimumCellSide: CGFloat = 2.5
    /// The minimum once cells are far smaller than a point, as in a state or country, so a
    /// far-off city stays a readable blob rather than a speck.
    static let regionalMinimumCellSide: CGFloat = 6
    /// How strongly the period's cells are tinted over the map.
    static let mapTintAlpha: CGFloat = 0.8

    /// Where a place's cells fall in a thumbnail.
    struct Layout {
        /// Cell centres in the thumbnail's points, in the order of the cells.
        let centres: [CGPoint]
        /// Drawn cell side in points.
        let side: CGFloat
        /// A cell's true side in points, which can be far below `side`.
        let cellSide: CGFloat
        /// The ground the thumbnail covers.
        let mapRect: MKMapRect
    }

    static func layout(of cells: [CellID], size: CGSize = size) -> Layout? {
        guard let first = cells.first else { return nil }
        let points = AtlasGeometry.mapPoints(for: cells)
        let box = AtlasGeometry.boundingMapRect(of: points)
        let cell = FogOverlayRenderer.cellMapSize(at: GridMath.center(for: first))
        let inset = size.width * 0.1
        let fit = min((size.width - 2 * inset) / max(box.width + cell, cell * minimumCellsAcross),
                      (size.height - 2 * inset) / max(box.height + cell, cell * minimumCellsAcross))
        let side = max(cell * fit, cell * fit < 0.5 ? regionalMinimumCellSide : minimumCellSide)
        let centres = points.map {
            CGPoint(x: size.width / 2 + ($0.x - box.midX) * fit, y: size.height / 2 + ($0.y - box.midY) * fit)
        }
        let mapRect = MKMapRect(x: box.midX - size.width / 2 / fit, y: box.midY - size.height / 2 / fit,
                                width: size.width / fit, height: size.height / fit)
        return Layout(centres: centres, side: side, cellSide: cell * fit, mapRect: mapRect)
    }

    /// - Parameter map: a picture of `layout(of:).mapRect`. With one, every cell is a glowing
    ///   clearing in the share image's fog and the period's cells are tinted; without, every
    ///   cell is a flat square on plain fog.
    static func image(cells: [(id: CellID, kind: AtlasCellKind)], isDark: Bool, map: UIImage? = nil,
                      size: CGSize = size, scale: CGFloat = 2) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format).image { renderer in
            let context = renderer.cgContext
            let bounds = CGRect(origin: .zero, size: size)
            let layout = Self.layout(of: cells.map(\.id), size: size)
            func fill(_ kind: AtlasCellKind) {
                guard let layout else { return }
                for (index, entry) in cells.enumerated() where entry.kind == kind {
                    let centre = layout.centres[index]
                    let rect = CGRect(x: centre.x - layout.side / 2, y: centre.y - layout.side / 2,
                                      width: layout.side, height: layout.side)
                    // Round over the map, so the glow of the clearing shows around the tint.
                    if map == nil { context.fill(rect) } else { context.fillEllipse(in: rect) }
                }
            }

            if let map, let layout {
                map.draw(in: bounds)
                // The share image's fog and glowing clearings, drawn in its units so a
                // thumbnail is lit the same way.
                let shrink = size.width / AtlasShareCard.size.width
                context.saveGState()
                context.scaleBy(x: shrink, y: shrink)
                AtlasShareCard.drawFog(
                    over: layout.centres.map { CGPoint(x: $0.x / shrink, y: $0.y / shrink) },
                    cellSize: layout.cellSide / shrink,
                    in: CGRect(x: 0, y: 0, width: size.width / shrink, height: size.height / shrink),
                    context: context)
                context.restoreGState()
            } else {
                context.setFillColor(AtlasPalette.fog(isDark: isDark).cgColor)
                context.fill(bounds)
            }

            // Later kinds are drawn over earlier ones, so the period's cells stay visible
            // where cells overlap at small scales.
            for kind in [AtlasCellKind.before, .visitedAgain, .new] where map == nil || kind != .before {
                // Over the dark fog the dark appearance's colours read best.
                let color = map == nil ? AtlasPalette.color(for: kind, isDark: isDark)
                                       : AtlasPalette.color(for: kind, isDark: true).withAlphaComponent(mapTintAlpha)
                context.setFillColor(color.cgColor)
                fill(kind)
            }
        }
    }

    // MARK: Map

    private static let maps = NSCache<NSString, UIImage>()

    private static func mapKey(_ rect: MKMapRect, size: CGSize, scale: CGFloat) -> NSString {
        "\(rect.minX),\(rect.minY),\(rect.width),\(rect.height),\(size.width),\(size.height),\(scale)" as NSString
    }

    /// The map picture already made for `rect`, if any.
    static func cachedMap(of rect: MKMapRect, size: CGSize = size, scale: CGFloat = 2) -> UIImage? {
        maps.object(forKey: mapKey(rect, size: size, scale: scale))
    }

    /// A picture of the light map over `rect`, kept for the next time the card is drawn.
    /// Nil without the network, or when the rectangle runs off the top or bottom of the world.
    static func map(of rect: MKMapRect, size: CGSize = size, scale: CGFloat = 2) async -> UIImage? {
        let world = MKMapSize.world
        guard rect.width > 0, rect.width <= world.width, rect.minY >= 0, rect.maxY <= world.height else { return nil }
        if let cached = cachedMap(of: rect, size: size, scale: scale) { return cached }

        let options = MKMapSnapshotter.Options()
        options.mapRect = rect
        // Photographed at twice the thumbnail's size and drawn at half, so place names are
        // in proportion to the small picture.
        options.size = CGSize(width: size.width * 2, height: size.height * 2)
        // Always the light map, as on the share image: the dark fog is the contrast.
        options.traitCollection = UITraitCollection { traits in
            traits.userInterfaceStyle = .light
            traits.displayScale = scale
        }
        let configuration = MKStandardMapConfiguration()
        configuration.pointOfInterestFilter = .excludingAll
        options.preferredConfiguration = configuration
        guard let image = try? await MKMapSnapshotter(options: options).start().image else { return nil }
        maps.setObject(image, forKey: mapKey(rect, size: size, scale: scale))
        return image
    }
}
