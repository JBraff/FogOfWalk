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

    static func image(cells: [(id: CellID, kind: AtlasCellKind)], isDark: Bool,
                      size: CGSize = size, scale: CGFloat = 2) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format).image { renderer in
            let context = renderer.cgContext
            context.setFillColor(AtlasPalette.fog(isDark: isDark).cgColor)
            context.fill(CGRect(origin: .zero, size: size))
            guard let first = cells.first else { return }

            let points = AtlasGeometry.mapPoints(for: cells.map(\.id))
            let box = AtlasGeometry.boundingMapRect(of: points)
            let cell = FogOverlayRenderer.cellMapSize(at: GridMath.center(for: first.id))
            let inset = size.width * 0.1
            let fit = min((size.width - 2 * inset) / max(box.width + cell, cell * minimumCellsAcross),
                          (size.height - 2 * inset) / max(box.height + cell, cell * minimumCellsAcross))
            let side = max(cell * fit, cell * fit < 0.5 ? regionalMinimumCellSide : minimumCellSide)

            // Later kinds are drawn over earlier ones, so the period's cells stay visible
            // where cells overlap at small scales.
            for kind in [AtlasCellKind.before, .visitedAgain, .new] {
                context.setFillColor(AtlasPalette.color(for: kind, isDark: isDark).cgColor)
                for (index, entry) in cells.enumerated() where entry.kind == kind {
                    let x = size.width / 2 + (points[index].x - box.midX) * fit
                    let y = size.height / 2 + (points[index].y - box.midY) * fit
                    context.fill(CGRect(x: x - side / 2, y: y - side / 2, width: side, height: side))
                }
            }
        }
    }
}
