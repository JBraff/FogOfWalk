import XCTest
import UIKit
import MapKit
import CoreLocation
@testable import FogOfWalk

/// Trail and Spotlight drawing. Follows `FogOverlayRendererTests`: a linear projection of a
/// 300 m region onto a 400 pt view, where one cell is about 67 pt.
@MainActor
final class SoftFogRendererTests: XCTestCase {

    let viewSize   = CGSize(width: 400, height: 400)
    let testCenter = CLLocationCoordinate2D(latitude: 40.7128, longitude: -74.0060)

    func converter(span meters: Double = 300) -> (CLLocationCoordinate2D) -> CGPoint {
        let r = MKCoordinateRegion(center: testCenter, latitudinalMeters: meters, longitudinalMeters: meters)
        let latMin = r.center.latitude  - r.span.latitudeDelta  / 2
        let lonMin = r.center.longitude - r.span.longitudeDelta / 2
        let size = viewSize
        return { coord in
            CGPoint(x: (coord.longitude - lonMin) / r.span.longitudeDelta * size.width,
                    y: (1 - (coord.latitude - latMin) / r.span.latitudeDelta) * size.height)
        }
    }

    func render(_ style: FogStyle, cells: [CellID], today: [CellID] = [],
                highlightActive: Bool = true, isDark: Bool = false,
                boost: Bool = false, span: Double = 300) -> CGImage {
        let renderer = SoftFogRenderer()
        let convert = converter(span: span)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let rect = CGRect(origin: .zero, size: viewSize)
        return UIGraphicsImageRenderer(size: viewSize, format: format).image { context in
            renderer.render(cells: cells, todayCells: today,
                            appearance: FogAppearance(style: style, highlightActive: highlightActive,
                                                      isDark: isDark, boostVisited: boost),
                            drawRect: rect, coordinateConverter: convert, pointsPerUnit: 1,
                            in: context.cgContext)
        }.cgImage!
    }

    var center: CellID { GridMath.cellID(for: testCenter) }

    func point(_ cell: CellID, span: Double = 300) -> CGPoint {
        converter(span: span)(GridMath.center(for: cell))
    }

    // MARK: - Fog

    func testFogCoversTheViewWithoutCells() {
        for style in [FogStyle.trail, .spotlight] {
            let image = render(style, cells: [])
            for pt in [CGPoint(x: 10, y: 10), CGPoint(x: 200, y: 200), CGPoint(x: 390, y: 390)] {
                XCTAssertGreaterThan(Int(pixelColor(at: pt, in: image).a), 200, "\(style) at \(pt)")
            }
        }
    }

    /// The mask is drawn upside down if its rows are flipped the wrong way. A cell north-east
    /// of the centre must clear there and not at its mirror image to the south-east.
    func testOffCentreCellClearsInPlace() {
        let cell = CellID(x: center.x + 1, y: center.y + 1)
        let image = render(.trail, cells: [cell], today: [])
        let pt = point(cell)
        XCTAssertLessThan(pt.y, viewSize.height / 2 - 20, "Sanity check: the cell sits above the centre")
        XCTAssertLessThan(Int(pixelColor(at: pt, in: image).a), 30)
        XCTAssertGreaterThan(Int(pixelColor(at: CGPoint(x: pt.x, y: viewSize.height - pt.y), in: image).a), 200)
        XCTAssertGreaterThan(Int(pixelColor(at: CGPoint(x: viewSize.width - pt.x, y: pt.y), in: image).a), 200)
    }

    func testAdjacentCellsMergeAndFogStaysFarAway() {
        let a = center, b = CellID(x: center.x + 1, y: center.y)
        let image = render(.trail, cells: [a, b])
        let mid = CGPoint(x: (point(a).x + point(b).x) / 2, y: point(a).y)
        XCTAssertLessThan(Int(pixelColor(at: mid, in: image).a), 30)
        XCTAssertGreaterThan(Int(pixelColor(at: CGPoint(x: 10, y: 10), in: image).a), 200)
    }

    func testCellsStayVisibleWhenZoomedOut() {
        let span = 300_000.0
        let image = render(.trail, cells: [center], span: span)
        XCTAssertLessThan(Int(pixelColor(at: point(center, span: span), in: image).a), 80,
                          "The 3 pt minimum must keep a lone cell visible at country zoom")
    }

    func testDarkModeUsesADarkerFogForSpotlight() {
        let light = pixelColor(at: CGPoint(x: 10, y: 10), in: render(.spotlight, cells: []))
        let dark  = pixelColor(at: CGPoint(x: 10, y: 10), in: render(.spotlight, cells: [], isDark: true))
        XCTAssertLessThan(Int(dark.r) + Int(dark.g) + Int(dark.b), Int(light.r) + Int(light.g) + Int(light.b))
    }

    func testTrailIgnoresDarkMode() {
        let light = render(.trail, cells: [center], today: [center])
        let dark  = render(.trail, cells: [center], today: [center], isDark: true)
        for p in [CGPoint(x: 10, y: 10), point(center, span: 300)] {
            let l = pixelColor(at: p, in: light), d = pixelColor(at: p, in: dark)
            XCTAssertEqual([l.r, l.g, l.b, l.a], [d.r, d.g, d.b, d.a])
        }
    }

    // MARK: - Spotlight

    func testSpotlightVeilsEarlierWalksWhileTheHighlightIsOn() {
        let earlier = center, today = CellID(x: center.x + 1, y: center.y + 1)
        let image = render(.spotlight, cells: [earlier, today], today: [today])
        let veil = Int(pixelColor(at: point(earlier), in: image).a)
        XCTAssertGreaterThan(veil, 40, "Earlier walks keep a light veil")
        XCTAssertLessThan(veil, 160, "The veil is lighter than the fog")
        XCTAssertLessThan(Int(pixelColor(at: point(today), in: image).a), 30)

        let off = render(.spotlight, cells: [earlier, today], today: [], highlightActive: false)
        XCTAssertLessThan(Int(pixelColor(at: point(earlier), in: off).a), 30,
                          "With the highlight off, every visited cell is clear")
    }

    // MARK: - Trail

    func isTrail(_ p: (r: UInt8, g: UInt8, b: UInt8, a: UInt8)) -> Bool {
        p.a > 200 && p.r > 200 && p.g < 150 && p.b < 120
    }

    func testTrailRunsThroughTodaysCells() {
        let a = center, b = CellID(x: center.x + 1, y: center.y)
        let image = render(.trail, cells: [a, b], today: [a, b])
        let mid = CGPoint(x: (point(a).x + point(b).x) / 2, y: point(a).y)
        XCTAssertTrue(isTrail(pixelColor(at: point(a), in: image)))
        XCTAssertTrue(isTrail(pixelColor(at: mid, in: image)), "Neighbours are joined by a line")
        // Off the line, the cell is clear map.
        let beside = CGPoint(x: point(a).x, y: point(a).y + 15)
        XCTAssertLessThan(Int(pixelColor(at: beside, in: image).a), 30)
    }

    func testLoneTodayCellShowsADot() {
        let image = render(.trail, cells: [center], today: [center])
        XCTAssertTrue(isTrail(pixelColor(at: point(center), in: image)))
    }

    /// A missed location sample leaves one cell out of a walk. The trail still crosses it.
    func testTrailBridgesAOneCellGap() {
        let a = center, b = CellID(x: center.x + 2, y: center.y)
        let image = render(.trail, cells: [a, b], today: [a, b])
        let gap = point(CellID(x: center.x + 1, y: center.y))
        XCTAssertTrue(isTrail(pixelColor(at: gap, in: image)), "The line runs across the missing cell")
    }

    func testTrailLeavesAWideGapOpen() {
        let a = center, b = CellID(x: center.x + 3, y: center.y)
        let image = render(.trail, cells: [a, b], today: [a, b])
        let gap = point(CellID(x: center.x + 1, y: center.y))
        XCTAssertFalse(isTrail(pixelColor(at: gap, in: image)))
    }

    func testNoTrailWithoutTodayCells() {
        let image = render(.trail, cells: [center], today: [])
        XCTAssertLessThan(Int(pixelColor(at: point(center), in: image).a), 30)
    }

    // MARK: - Tile seams

    /// MapKit draws fog tile by tile. A blurred edge must come out the same whether a cell is
    /// drawn into one wide rectangle or into two adjacent tiles. Zoomed in, the blur reaches
    /// well past a fixed 24 pt, so the mask must be padded by the blur's real reach.
    func testTiledRenderingMatchesOneRectangleAcrossASeam() {
        let cellPoints: CGFloat = 100
        let tileWidth: CGFloat = 256
        let size = CGSize(width: tileWidth * 2, height: 256)
        let step = kCellSizeMeters / GridMath.metersPerDegree
        let origin = CellID(x: Int32(testCenter.longitude / step), y: Int32(testCenter.latitude / step))
        let convert: (CLLocationCoordinate2D) -> CGPoint = { coord in
            CGPoint(x: (coord.longitude / step - Double(origin.x)) * cellPoints,
                    y: (Double(origin.y) + 2 - coord.latitude / step) * cellPoints)
        }
        // Centre about 100 pt left of the seam at x = 256, as in the review case.
        let cell = CellID(x: origin.x + 1, y: origin.y)
        XCTAssertEqual(convert(GridMath.center(for: cell)).x, tileWidth - 106, accuracy: 1)

        func image(tiles: [CGRect]) -> CGImage {
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            return UIGraphicsImageRenderer(size: size, format: format).image { context in
                for tile in tiles {
                    SoftFogRenderer().render(cells: [cell], todayCells: [],
                                             appearance: FogAppearance(style: .trail),
                                             drawRect: tile, coordinateConverter: convert,
                                             pointsPerUnit: 1, in: context.cgContext)
                }
            }.cgImage!
        }
        let whole = image(tiles: [CGRect(origin: .zero, size: size)])
        let tiled = image(tiles: [CGRect(x: 0, y: 0, width: tileWidth, height: size.height),
                                  CGRect(x: tileWidth, y: 0, width: tileWidth, height: size.height)])
        let wholeBuffer = pixelBuffer(for: whole), tiledBuffer = pixelBuffer(for: tiled)
        let y = convert(GridMath.center(for: cell)).y
        for x in stride(from: tileWidth - 8, through: tileWidth + 8, by: 1) {
            let a = pixelColor(at: CGPoint(x: x, y: y), in: wholeBuffer, width: whole.width, height: whole.height).a
            let b = pixelColor(at: CGPoint(x: x, y: y), in: tiledBuffer, width: tiled.width, height: tiled.height).a
            XCTAssertLessThanOrEqual(abs(Int(a) - Int(b)), 3, "Fog differs across the seam at x = \(x)")
        }
    }

    /// The smoothed trail is drawn tile by tile from the cells each tile reads, which stop a
    /// little past its edge. A staircase walk crossing the seam must still meet there.
    func testTrailCurveMatchesAcrossASeam() {
        let step = kCellSizeMeters / GridMath.metersPerDegree
        let origin = CellID(x: Int32(testCenter.longitude / step), y: Int32(testCenter.latitude / step))
        // Right, up, right, up: a diagonal walk through ten cells.
        var cells: [CellID] = []
        for i in Int32(0)..<5 { cells += [CellID(x: origin.x + i, y: origin.y + i),
                                          CellID(x: origin.x + i + 1, y: origin.y + i)] }
        assertTrailMatchesAcrossSeam(cells: cells, cellPoints: 100, origin: origin, seamX: 256)
    }

    /// One walk goes round a block eight cells off and returns two cells from where it left,
    /// and the seam cuts through that gap. Whether the gap is bridged must not depend on how
    /// much of the detour a tile reads.
    func testTrailBridgeMatchesAcrossASeamWithADistantDetour() {
        let step = kCellSizeMeters / GridMath.metersPerDegree
        let origin = CellID(x: Int32(testCenter.longitude / step), y: Int32(testCenter.latitude / step))
        func at(_ dx: Int, _ dy: Int) -> CellID { CellID(x: origin.x + Int32(dx), y: origin.y + Int32(dy)) }
        var cells = (-8...0).map { at($0, 0) }
        cells += (1...6).map { at(-8, $0) }
        cells += (-7...2).map { at($0, 6) }
        cells += (0...5).map { at(2, $0) }
        // Cell (1, 0), the missing one, sits on the seam.
        assertTrailMatchesAcrossSeam(cells: cells, cellPoints: 40, origin: origin, seamX: 40 * 9 + 20)
    }

    /// Draws `cells` in one rectangle and in two tiles that each read only the cells within
    /// the renderer's reach of their own edges, and checks the trail is the same around `seamX`.
    func assertTrailMatchesAcrossSeam(cells: [CellID], cellPoints: CGFloat, origin: CellID,
                                      seamX: CGFloat, file: StaticString = #filePath, line: UInt = #line) {
        let step = kCellSizeMeters / GridMath.metersPerDegree
        // Cell (origin.x + 1, origin.y) is centred on the seam.
        let shift = seamX - (CGFloat(1) + 0.5) * cellPoints
        let size = CGSize(width: seamX * 2, height: cellPoints * 8)
        let convert: (CLLocationCoordinate2D) -> CGPoint = { coord in
            CGPoint(x: (coord.longitude / step - Double(origin.x)) * cellPoints + shift,
                    y: (Double(origin.y) + 7 - coord.latitude / step) * cellPoints)
        }
        func image(tiles: [CGRect]) -> CGImage {
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            return UIGraphicsImageRenderer(size: size, format: format).image { context in
                for tile in tiles {
                    let reach = SoftFogRenderer.reachPoints(cellPoints: cellPoints, minPoints: 3)
                    let read = tile.insetBy(dx: -reach, dy: -reach)
                    let near = cells.filter { read.contains(convert(GridMath.center(for: $0))) }
                    SoftFogRenderer().render(cells: near, todayCells: near,
                                             appearance: FogAppearance(style: .trail),
                                             drawRect: tile, coordinateConverter: convert,
                                             pointsPerUnit: 1, in: context.cgContext)
                }
            }.cgImage!
        }
        let whole = image(tiles: [CGRect(origin: .zero, size: size)])
        let tiled = image(tiles: [CGRect(x: 0, y: 0, width: seamX, height: size.height),
                                  CGRect(x: seamX, y: 0, width: seamX, height: size.height)])
        let wholeBuffer = pixelBuffer(for: whole), tiledBuffer = pixelBuffer(for: tiled)
        var trailPixels = 0
        for y in stride(from: 0, to: Int(size.height), by: 2) {
            for x in Int(seamX) - 6...Int(seamX) + 6 {
                let a = pixelColor(at: CGPoint(x: x, y: y), in: wholeBuffer, width: whole.width, height: whole.height)
                let b = pixelColor(at: CGPoint(x: x, y: y), in: tiledBuffer, width: tiled.width, height: tiled.height)
                if isTrail(a) { trailPixels += 1 }
                XCTAssertEqual(isTrail(a), isTrail(b), "Trail differs across the seam at (\(x), \(y))",
                               file: file, line: line)
            }
        }
        XCTAssertGreaterThan(trailPixels, 0, "The walk crosses the seam", file: file, line: line)
    }

    /// Zoomed out to a continent, a cell projects far below a point. Boost visited areas
    /// widens its hole from the usual 3 pt floor to 8 pt in every style.
    func testBoostWidensZoomedOutCellsInEveryStyle() {
        let span = 5_000_000.0
        let c = point(center, span: span)
        func clearedPixels(_ image: CGImage) -> Int {
            // Draw the image once: the CGImage overload of pixelColor redraws it for every pixel read.
            let buffer = pixelBuffer(for: image)
            var count = 0
            for dx in -15...15 { for dy in -15...15
                where pixelColor(at: CGPoint(x: c.x + CGFloat(dx), y: c.y + CGFloat(dy)), in: buffer,
                                 width: image.width, height: image.height).a < 100 {
                count += 1
            } }
            return count
        }
        func images(boost: Bool) -> [(String, CGImage)] {
            let look = FogAppearance(style: .original, boostVisited: boost)
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            let original = UIGraphicsImageRenderer(size: viewSize, format: format).image { context in
                FogRenderer().render(cells: [center], drawRect: CGRect(origin: .zero, size: viewSize),
                                     coordinateConverter: converter(span: span),
                                     minRadius: look.minCellScreenPoints, in: context.cgContext)
            }.cgImage!
            return [("original", original),
                    ("trail", render(.trail, cells: [center], boost: boost, span: span)),
                    ("spotlight", render(.spotlight, cells: [center], highlightActive: false,
                                         boost: boost, span: span))]
        }
        XCTAssertEqual(FogAppearance().minCellScreenPoints, 3)
        XCTAssertEqual(FogAppearance(boostVisited: true).minCellScreenPoints, 8)
        for ((name, plain), (_, boosted)) in zip(images(boost: false), images(boost: true)) {
            let before = clearedPixels(plain), after = clearedPixels(boosted)
            XCTAssertGreaterThan(before, 0, "\(name): the cell should show without boost")
            // An 8 pt disc clears 150 to 200 pixels, less for Original's faded edge. The soft styles' coarse mask already
            // spreads a 3 pt disc to about 100, so the ratio is smaller there than for Original.
            XCTAssertGreaterThan(after, before * 3 / 2, "\(name): \(before) → \(after) clear pixels")
            XCTAssertGreaterThan(after, 120, "\(name): boosted hole should be about 16 pt across")
        }
    }

    func testReachCoversTheBoostedMinimum() {
        for cellPoints: CGFloat in [0.01, 1, 5] {
            XCTAssertGreaterThanOrEqual(
                SoftFogRenderer.reachPoints(cellPoints: cellPoints,
                                            minPoints: FogOverlayRenderer.kBoostedMinCellScreenPoints),
                FogOverlayRenderer.kBoostedMinCellScreenPoints)
        }
    }

    func testReachCoversTheBlurAtEveryZoom() {
        for cellPoints: CGFloat in [0.5, 5, 20, 60, 100, 400] {
            let reach = SoftFogRenderer.reachPoints(cellPoints: cellPoints, minPoints: 3)
            XCTAssertGreaterThanOrEqual(reach, SoftFogRenderer.blurReachPoints(cellPoints: cellPoints)
                                        + max(cellPoints * SoftFogRenderer.holeRadiusFactor, 3))
        }
        XCTAssertGreaterThanOrEqual(SoftFogRenderer.blurReachPoints(cellPoints: 100), 56,
                                    "Four passes of the 15-pixel kernel spread 28 mask pixels")
    }

    // MARK: - Performance

    /// Zoomed out, the original style draws a gradient per cell while the soft styles fill one
    /// mask, so a dense tile must render no slower in Trail or Spotlight than in Original.
    func testDenseCityTileRendersNoSlowerThanOriginal() {
        let tile = CGRect(x: 0, y: 0, width: 256, height: 256)
        let cellsAcross = 512
        let cellPoints = tile.width / CGFloat(cellsAcross)
        let step = kCellSizeMeters / GridMath.metersPerDegree
        let origin = CellID(x: Int32(testCenter.longitude / step), y: Int32(testCenter.latitude / step))
        let convert: (CLLocationCoordinate2D) -> CGPoint = { coord in
            CGPoint(x: (coord.longitude / step - Double(origin.x)) * cellPoints,
                    y: (Double(origin.y) + Double(cellsAcross) - coord.latitude / step) * cellPoints)
        }
        // A deterministic random walk of 20,000 cells, 300 of them walked today.
        var seed: UInt64 = 7
        var visited = Set<CellID>()
        var x: Int32 = 256, y: Int32 = 256
        while visited.count < 20_000 {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            switch seed >> 62 {
            case 0: x = min(x + 1, 511)
            case 1: x = max(x - 1, 0)
            case 2: y = min(y + 1, 511)
            default: y = max(y - 1, 0)
            }
            visited.insert(CellID(x: origin.x + x, y: origin.y + y))
        }
        let cells = Array(visited)
        let today = Array(cells.prefix(300))

        func median(_ draw: (CGContext) -> Void) -> Double {
            var times: [Double] = []
            for _ in 0..<5 {
                let ctx = CGContext(data: nil, width: 512, height: 512, bitsPerComponent: 8, bytesPerRow: 0,
                                    space: CGColorSpaceCreateDeviceRGB(),
                                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
                ctx.scaleBy(x: 2, y: 2)
                let start = CFAbsoluteTimeGetCurrent()
                draw(ctx)
                times.append(CFAbsoluteTimeGetCurrent() - start)
            }
            return times.sorted()[2]
        }
        let original = FogRenderer(), soft = SoftFogRenderer()
        let originalTime = median {
            original.render(cells: cells, recentCells: today, drawRect: tile,
                            coordinateConverter: convert, minRadius: 3, in: $0)
        }
        for style in [FogStyle.trail, .spotlight] {
            let softTime = median {
                soft.render(cells: cells, todayCells: today,
                            appearance: FogAppearance(style: style, highlightActive: true),
                            drawRect: tile, coordinateConverter: convert, pointsPerUnit: 1, in: $0)
            }
            XCTContext.runActivity(named: String(format: "%@: %.1f ms, original %.1f ms",
                                                 style.title, softTime * 1000, originalTime * 1000)) { _ in }
            XCTAssertLessThanOrEqual(softTime, originalTime,
                "\(style): \(softTime * 1000) ms vs original \(originalTime * 1000) ms")
        }
    }
}
