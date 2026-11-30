import MapKit
import UIKit
import CoreLocation

// MARK: - FogOverlay

/// A world-spanning MKOverlay that registers fog rendering with MapKit.
/// The actual drawing is performed by FogOverlayRenderer.
final class FogOverlay: NSObject, MKOverlay {
    var coordinate:       CLLocationCoordinate2D { CLLocationCoordinate2D(latitude: 0, longitude: 0) }
    var boundingMapRect:  MKMapRect              { .world }
}

// MARK: - FogRenderer

/// Pure Core Graphics fog rendering — no MapKit dependency.
/// Fills a rect with semi-transparent grey fog, then punches soft-edged transparent
/// holes over explored cells using radial gradients in `.destinationOut` blend mode.
///
/// Separated from MKOverlayRenderer so unit tests can exercise the rendering logic
/// without needing a live MapKit context.
struct FogRenderer {

    private let fogColor:          CGColor
    private let holeGradient:      CGGradient
    private let highlightGradient: CGGradient

    init() {
        // Resolve at init time (always called on the main thread before use).
        fogColor = UIColor.systemGray.withAlphaComponent(0.92).cgColor

        let cs         = CGColorSpaceCreateDeviceRGB()
        let gradColors = [UIColor.black.cgColor, UIColor.black.cgColor, UIColor.clear.cgColor]
        let gradLocs: [CGFloat] = [0.0, 0.7, 1.0]
        // Constants are compile-time; force-unwrap is safe.
        holeGradient = CGGradient(
            colorsSpace: cs, colors: gradColors as CFArray, locations: gradLocs)!

        // Warm golden tint for recently explored cells.
        let gold      = UIColor(red: 1.0, green: 0.78, blue: 0.2, alpha: 0.22).cgColor
        let goldClear = UIColor(red: 1.0, green: 0.78, blue: 0.2, alpha: 0.0).cgColor
        let highlightColors = [gold, gold, goldClear]
        let highlightLocs: [CGFloat] = [0.0, 0.65, 1.0]
        highlightGradient = CGGradient(
            colorsSpace: cs, colors: highlightColors as CFArray, locations: highlightLocs)!
    }

    /// Renders fog into `context` within `drawRect`, punching transparent holes
    /// at the screen positions returned by `coordinateConverter` for each cell,
    /// and overlaying a warm golden tint on `recentCells`.
    func render(
        cells: [CellID],
        recentCells: [CellID] = [],
        drawRect: CGRect,
        coordinateConverter: (CLLocationCoordinate2D) -> CGPoint,
        minRadius: CGFloat = 0,
        in context: CGContext
    ) {
        // 1. Flood-fill with fog.
        context.setFillColor(fogColor)
        context.fill(drawRect)

        guard !cells.isEmpty else { return }

        // 2. Punch holes for each visited cell.
        context.setBlendMode(.destinationOut)
        for cell in cells {
            drawHole(for: cell, drawRect: drawRect, coordinateConverter: coordinateConverter,
                     minRadius: minRadius, in: context)
        }
        context.setBlendMode(.normal)

        // 3. Overlay golden tint on recently visited cells.
        guard !recentCells.isEmpty else { return }
        for cell in recentCells {
            drawHighlight(for: cell, drawRect: drawRect, coordinateConverter: coordinateConverter,
                          minRadius: minRadius, in: context)
        }
    }

    private func cellGeometry(
        for cell: CellID,
        coordinateConverter: (CLLocationCoordinate2D) -> CGPoint,
        minRadius: CGFloat
    ) -> (center: CGPoint, radius: CGFloat) {
        let b = GridMath.bounds(for: cell)
        let minPt = coordinateConverter(CLLocationCoordinate2D(latitude: b.min.latitude,
                                                                longitude: b.min.longitude))
        let maxPt = coordinateConverter(CLLocationCoordinate2D(latitude: b.max.latitude,
                                                                longitude: b.max.longitude))
        let center = CGPoint(x: (minPt.x + maxPt.x) / 2,
                             y: (minPt.y + maxPt.y) / 2)
        // 10% overlap so adjacent explored cells merge without visible seams.
        // Floored so cells stay visible on screen at low zoom, where the raw
        // projected radius would otherwise shrink toward zero (see minRadius
        // computation in FogOverlayRenderer.draw, which compensates for zoomScale).
        let rawRadius = max(abs(maxPt.x - minPt.x), abs(maxPt.y - minPt.y)) * 0.9
        return (center, max(rawRadius, minRadius))
    }

    private func drawHole(
        for cell: CellID,
        drawRect: CGRect,
        coordinateConverter: (CLLocationCoordinate2D) -> CGPoint,
        minRadius: CGFloat,
        in context: CGContext
    ) {
        let (center, radius) = cellGeometry(for: cell, coordinateConverter: coordinateConverter,
                                             minRadius: minRadius)
        guard radius > 0.5 else { return }  // skip sub-pixel cells
        let gradientRect = CGRect(x: center.x - radius, y: center.y - radius,
                                  width: radius * 2,    height: radius * 2)
        guard gradientRect.intersects(drawRect) else { return }

        // Both gradient stops end at alpha 0, so `.drawsAfterEndLocation` — which fills the
        // entire clip region with the end color beyond `endRadius` — was a full-clip no-op
        // that cost a rasterization pass per visited cell. `options: []` is pixel-identical.
        context.drawRadialGradient(
            holeGradient,
            startCenter: center, startRadius: 0,
            endCenter:   center, endRadius:   radius,
            options:     []
        )
    }

    private func drawHighlight(
        for cell: CellID,
        drawRect: CGRect,
        coordinateConverter: (CLLocationCoordinate2D) -> CGPoint,
        minRadius: CGFloat,
        in context: CGContext
    ) {
        let (center, radius) = cellGeometry(for: cell, coordinateConverter: coordinateConverter,
                                             minRadius: minRadius)
        guard radius > 0.5 else { return }
        let gradientRect = CGRect(x: center.x - radius, y: center.y - radius,
                                  width: radius * 2,    height: radius * 2)
        guard gradientRect.intersects(drawRect) else { return }

        // Same reasoning as drawHole: the gold gradient also ends at alpha 0.
        context.drawRadialGradient(
            highlightGradient,
            startCenter: center, startRadius: 0,
            endCenter:   center, endRadius:   radius,
            options:     []
        )
    }
}

// MARK: - FogAppearance

/// Everything besides the cells that changes how fog is drawn. A change redraws every tile.
struct FogAppearance: Equatable {
    var style: FogStyle = .original
    /// True while the today highlight is on, even before anything is walked today.
    var highlightActive = false
    var isDark = false
    /// Boost visited areas: a larger minimum size, so cells stay easy to spot zoomed far out.
    var boostVisited = false

    /// Smallest on-screen radius, in points, of a visited cell's hole.
    var minCellScreenPoints: CGFloat {
        boostVisited ? FogOverlayRenderer.kBoostedMinCellScreenPoints
                     : FogOverlayRenderer.kMinCellScreenPoints
    }
}

// MARK: - FogOverlayRenderer

/// Bridges FogRenderer and SoftFogRenderer into MapKit's overlay rendering pipeline.
/// MapKit calls `draw(_:zoomScale:in:)` on background threads; all state shared
/// with the main thread is protected by `NSLock` via `snapshot` and `appearance`.
/// Not `final`: `FogRefreshTests` subclasses it to record redraw requests.
class FogOverlayRenderer: MKOverlayRenderer {

    /// Minimum on-screen radius (in points) for a visited-cell hole, regardless of zoom.
    /// Without this, a cell's raw projected radius shrinks proportionally with zoomScale
    /// and eventually becomes imperceptible when the map is zoomed far out.
    static let kMinCellScreenPoints: CGFloat = 3.0
    /// The minimum radius while Boost visited areas is on. It only takes effect once cells
    /// project smaller than this, so street-level views look the same.
    static let kBoostedMinCellScreenPoints: CGFloat = 8.0

    // MARK: Thread-safe state

    private let lock = NSLock()
    private var _snapshot: CellSnapshot
    private var _appearance: FogAppearance

    /// Replace atomically from the main thread whenever the visited-cell set changes.
    var snapshot: CellSnapshot {
        get { lock.withLock { _snapshot } }
        set { lock.withLock { _snapshot = newValue } }
    }

    var appearance: FogAppearance {
        get { lock.withLock { _appearance } }
        set { lock.withLock { _appearance = newValue } }
    }

    private let fogRenderer  = FogRenderer()
    private let softRenderer = SoftFogRenderer()

    // MARK: Init

    init(overlay: MKOverlay, snapshot: CellSnapshot, appearance: FogAppearance = FogAppearance()) {
        self._snapshot   = snapshot
        self._appearance = appearance
        super.init(overlay: overlay)
    }

    // MARK: Drawing

    override func draw(_ mapRect: MKMapRect, zoomScale: MKZoomScale, in context: CGContext) {
        let (snap, look) = lock.withLock { (_snapshot, _appearance) }
        let drawRect = rect(for: mapRect)   // CGRect in renderer space — set up by MapKit

        // Drawing reaches past the cell (minimum size, and for soft styles blur and trail
        // width), so cells that far outside the tile are read too; otherwise their edges
        // would be cut at tile seams.
        let minPoints = look.minCellScreenPoints
        let reach: Double = zoomScale <= 0 ? 0
            : look.style == .original ? Double(minPoints) / Double(zoomScale)
            : Self.softReach(around: mapRect, zoomScale: zoomScale, minPoints: minPoints)
        let queryRect = reach > 0 ? mapRect.insetBy(dx: -reach, dy: -reach).intersection(.world) : mapRect
        let (latRange, lonRange) = Self.cellQueryRanges(for: queryRect)
        let cells   = snap.visitedCells(inLatRange: latRange, lonRange: lonRange)
        let recent  = snap.recentCells(inLatRange: latRange, lonRange: lonRange)

        // draw(_:zoomScale:in:) draws into a context whose transform already bakes in
        // zoomScale, so a fixed radius in this coordinate space shrinks proportionally
        // as the map zooms out. Dividing the desired on-screen minimum by zoomScale
        // converts it into this renderer's coordinate space, keeping it constant on screen.
        let minRadius: CGFloat = zoomScale > 0
            ? minPoints / CGFloat(zoomScale)
            : 0
        let converter: (CLLocationCoordinate2D) -> CGPoint = { [weak self] coord in
            self?.point(for: MKMapPoint(coord)) ?? .zero
        }

        switch look.style {
        case .original:
            fogRenderer.render(
                cells: cells,
                recentCells: recent,
                drawRect: drawRect,
                coordinateConverter: converter,
                minRadius: minRadius,
                in: context
            )
        case .trail, .spotlight:
            softRenderer.render(
                cells: cells,
                todayCells: recent,
                appearance: look,
                drawRect: drawRect,
                coordinateConverter: converter,
                pointsPerUnit: max(CGFloat(zoomScale), .leastNonzeroMagnitude),
                in: context
            )
        }
    }

    /// The latitude and longitude ranges covering `mapRect`, padded by one cell. Read from
    /// the rectangle's corners: on the Mercator map a rectangle's centre point is not halfway
    /// between its top and bottom latitudes, so centre ± half the span misses a band along
    /// the southern edge of a large zoomed-out tile in the northern hemisphere.
    static func cellQueryRanges(for mapRect: MKMapRect)
        -> (lat: ClosedRange<Double>, lon: ClosedRange<Double>) {
        let northWest = MKMapPoint(x: mapRect.minX, y: mapRect.minY).coordinate
        let southEast = MKMapPoint(x: mapRect.maxX, y: mapRect.maxY).coordinate
        let margin = kCellSizeMeters / GridMath.metersPerDegree
        return ((southEast.latitude - margin)...(northWest.latitude + margin),
                (northWest.longitude - margin)...(southEast.longitude + margin))
    }

    /// How far, in map points, a soft-style cell drawn in `mapRect` can reach from its centre.
    static func softReach(around mapRect: MKMapRect, zoomScale: MKZoomScale,
                          minPoints: CGFloat) -> Double {
        let cellPoints = cellMapSize(at: MKMapPoint(x: mapRect.midX, y: mapRect.midY).coordinate)
            * Double(zoomScale)
        return Double(SoftFogRenderer.reachPoints(cellPoints: CGFloat(cellPoints), minPoints: minPoints))
            / Double(zoomScale)
    }

    /// The larger side of the cell at `coordinate` in map points; north-south grows with
    /// latitude on the Mercator map.
    static func cellMapSize(at coordinate: CLLocationCoordinate2D) -> Double {
        let b = GridMath.bounds(for: GridMath.cellID(for: coordinate))
        let a = MKMapPoint(b.min), c = MKMapPoint(b.max)
        return max(abs(c.x - a.x), abs(c.y - a.y))
    }
}
