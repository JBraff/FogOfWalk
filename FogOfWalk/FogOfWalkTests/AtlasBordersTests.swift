import XCTest
import MapKit
@testable import FogOfWalk

@MainActor
final class AtlasBordersTests: XCTestCase {

    private func cellID(latitude: Double, longitude: Double) -> CellID {
        GridMath.cellID(for: CLLocationCoordinate2D(latitude: latitude, longitude: longitude))
    }

    private func point(latitude: Double, longitude: Double) -> MKMapPoint {
        MKMapPoint(CLLocationCoordinate2D(latitude: latitude, longitude: longitude))
    }

    func testTheBundledFileHoldsCountriesAndUSStates() {
        let borders = AtlasBorders.bundled
        XCTAssertGreaterThan(borders.filter { $0.level == .countries }.count, 200)
        XCTAssertEqual(borders.filter { $0.level == .states }.count, 51, "The 50 states and DC")
    }

    func testAPlaceGetsTheBorderAroundIt() {
        let monaco = [cellID(latitude: 43.7384, longitude: 7.4246)]
        XCTAssertEqual(AtlasBorders.border(around: monaco, level: .countries)?.name, "Monaco")
        let paris = [cellID(latitude: 48.8566, longitude: 2.3522)]
        XCTAssertEqual(AtlasBorders.border(around: paris, level: .countries)?.name, "France")
        let manhattan = [cellID(latitude: 40.7831, longitude: -73.9712)]
        XCTAssertEqual(AtlasBorders.border(around: manhattan, level: .states)?.name, "New York")
        XCTAssertNil(AtlasBorders.border(around: manhattan, level: .cities), "Cities have no borders")
    }

    func testAPlaceJustOffTheSimplifiedCoastGetsTheNearestBorderButOpenSeaGetsNone() {
        // Monaco's harbour mouth, a few hundred metres out.
        let harbour = [cellID(latitude: 43.7345, longitude: 7.4310)]
        XCTAssertEqual(AtlasBorders.border(around: harbour, level: .countries)?.name, "Monaco")
        let atlantic = [cellID(latitude: 30, longitude: -40)]
        XCTAssertNil(AtlasBorders.border(around: atlantic, level: .countries))
    }

    func testMostOfThePlaceWinsTheVote() {
        // A Monaco place with one cell labelled into it from just over the French side.
        let cells = Array(repeating: cellID(latitude: 43.7384, longitude: 7.4246), count: 5)
            + [cellID(latitude: 43.7600, longitude: 7.4100)]
        XCTAssertEqual(AtlasBorders.border(around: cells, level: .countries)?.name, "Monaco")
    }

    func testATieAlwaysGoesToTheSameBorder() {
        // Two squares about 15 km across, side by side on the equator.
        let size = 100_000.0
        let origin = point(latitude: 0, longitude: 0)
        let square = { (x: Double) in
            [MKMapPoint(x: origin.x + x, y: origin.y), MKMapPoint(x: origin.x + x + size, y: origin.y),
             MKMapPoint(x: origin.x + x + size, y: origin.y + size), MKMapPoint(x: origin.x + x, y: origin.y + size)]
        }
        let first = AtlasBorder(level: .countries, name: "First", rings: [square(0)])
        let second = AtlasBorder(level: .countries, name: "Second", rings: [square(2 * size)])
        // One cell in each; repeated, as dictionary order once made the winner random.
        let cells = [size / 2, 2.5 * size].map {
            GridMath.cellID(for: MKMapPoint(x: origin.x + $0, y: origin.y + size / 2).coordinate)
        }
        for _ in 0..<10 {
            XCTAssertEqual(AtlasBorders.border(around: cells, level: .countries, in: [first, second])?.name, "First")
        }
    }

    func testAHoleIsOutside() {
        let square = { (size: Double) in
            [MKMapPoint(x: -size, y: -size), MKMapPoint(x: size, y: -size),
             MKMapPoint(x: size, y: size), MKMapPoint(x: -size, y: size)]
        }
        let border = AtlasBorder(level: .countries, name: "Ring", rings: [square(10), square(5)])
        XCTAssertTrue(border.contains(MKMapPoint(x: 7, y: 0)))
        XCTAssertFalse(border.contains(MKMapPoint(x: 0, y: 0)))
        XCTAssertFalse(border.contains(MKMapPoint(x: 20, y: 0)))
        XCTAssertEqual(border.mainRing, 0)
        XCTAssertEqual(border.distance(to: MKMapPoint(x: 20, y: 0)), 10, accuracy: 0.0001)
    }

    func testTheMainRingIsTheMainland() throws {
        let france = try XCTUnwrap(AtlasBorders.bundled.first { $0.level == .countries && $0.name == "France" })
        XCTAssertTrue(france.ringBoxes[france.mainRing].contains(point(latitude: 48.8566, longitude: 2.3522)),
                      "Not French Guiana or Corsica")
    }

    func testOnlyBordersTheDataDrawsWellFrameTheImage() throws {
        let named = { (name: String) in
            try XCTUnwrap(AtlasBorders.bundled.first { $0.level == .countries && $0.name == name })
        }
        XCTAssertFalse(try named("Monaco").frames, "Natural Earth's Monaco is coarser than Monaco")
        XCTAssertFalse(try named("Vatican").frames)
        XCTAssertTrue(try named("Liechtenstein").frames)
        XCTAssertTrue(try named("France").frames)
    }

    func testDamagedDataIsRejected() {
        XCTAssertNil(AtlasBorders.borders(from: Data("nope".utf8)))
        var truncated = Data("FWB1".utf8)
        truncated.append(contentsOf: [1, 0, 0, 0, 2, 3])
        XCTAssertNil(AtlasBorders.borders(from: truncated))
    }

    // MARK: - Framing

    func testABorderFramesTheWholePlace() throws {
        let monacoCell = cellID(latitude: 43.7384, longitude: 7.4246)
        let monaco = try XCTUnwrap(AtlasBorders.border(around: [monacoCell], level: .countries))
        let close = AtlasShareCard.mapRect(for: [monacoCell], level: .countries, border: monaco)
        let pointsPerMeter = MKMapPointsPerMeterAtLatitude(43.7384)
        XCTAssertLessThan(close.width / pointsPerMeter, 2_000, "The ground walked in Monaco fills the image")
        XCTAssertTrue(MKMapRectEqualToRect(close, AtlasShareCard.mapRect(for: [monacoCell], level: .cities)),
                      "Framed like a city")

        let townCell = cellID(latitude: 42.4440, longitude: -76.5019)
        let newYork = try XCTUnwrap(AtlasBorders.border(around: [townCell], level: .states))
        let state = AtlasShareCard.mapRect(for: [townCell], level: .states, border: newYork)
        XCTAssertTrue(state.contains(point(latitude: 40.7831, longitude: -73.9712)),
                      "A state walked in one town shows all of itself")
        XCTAssertTrue(state.contains(point(latitude: 44.9, longitude: -74.0)))
    }

    func testABorderNearlyMeetsTheImageEdges() throws {
        let paris = cellID(latitude: 48.8566, longitude: 2.3522)
        let france = try XCTUnwrap(AtlasBorders.border(around: [paris], level: .countries))
        let rect = AtlasShareCard.mapRect(for: [paris], level: .countries, border: france)
        let framed = france.frame(around: AtlasGeometry.boundingMapRect(of: AtlasGeometry.mapPoints(for: [paris])))
        let content = rect.height * (AtlasShareCard.contentBottom - AtlasShareCard.contentTop)
        XCTAssertLessThan(content, framed.height * 1.1, "France fills the space above the caption, not England too")
        XCTAssertTrue(rect.contains(framed.origin))
        XCTAssertTrue(rect.contains(MKMapPoint(x: framed.maxX, y: framed.maxY)))
    }

    func testATallPlaceGetsATallImage() throws {
        let newark = cellID(latitude: 40.7357, longitude: -74.1724)
        let newJersey = try XCTUnwrap(AtlasBorders.border(around: [newark], level: .states))
        let (tall, tallSize) = AtlasShareCard.frame(for: [newark], level: .states, border: newJersey)
        XCTAssertEqual(tall.height / tall.width, 16.0 / 9, accuracy: 0.0001)
        XCTAssertEqual(tallSize, AtlasShareCard.tallSize)
        let band = AtlasShareCard.contentBand(for: AtlasShareCard.tallSize)
        let capeMay = point(latitude: 38.94, longitude: -74.92)
        let highPoint = point(latitude: 41.32, longitude: -74.66)
        for point in [capeMay, highPoint] {
            let fraction = (point.y - tall.minY) / tall.height
            XCTAssertGreaterThan(fraction, band.top, "New Jersey sits between the wordmark and the caption")
            XCTAssertLessThan(fraction, band.bottom)
        }

        let paris = cellID(latitude: 48.8566, longitude: 2.3522)
        let france = try XCTUnwrap(AtlasBorders.border(around: [paris], level: .countries))
        let (square, squareSize) = AtlasShareCard.frame(for: [paris], level: .countries, border: france)
        XCTAssertEqual(square.height / square.width, 1.25, accuracy: 0.0001, "France stays 4:5")
        XCTAssertEqual(squareSize, AtlasShareCard.size)
    }

    func testAFarIslandIsFramedWithoutTheMainland() throws {
        let honolulu = cellID(latitude: 21.3069, longitude: -157.8583)
        let usa = try XCTUnwrap(AtlasBorders.border(around: [honolulu], level: .countries))
        let rect = AtlasShareCard.mapRect(for: [honolulu], level: .countries, border: usa)
        XCTAssertLessThan(rect.width / MKMapPointsPerMeterAtLatitude(21.3), 1_000_000, "Not the Pacific to Kansas")

        let ajaccio = cellID(latitude: 41.9192, longitude: 8.7386)
        let france = try XCTUnwrap(AtlasBorders.border(around: [ajaccio], level: .countries))
        XCTAssertEqual(france.name, "France")
        let corsica = AtlasShareCard.mapRect(for: [ajaccio], level: .countries, border: france)
        XCTAssertTrue(corsica.contains(point(latitude: 48.8566, longitude: 2.3522)), "Corsica is shown with the mainland")
    }

    func testRussiaEastOfTheDateLineIsNotFramedAcrossTheWorld() throws {
        let provideniya = cellID(latitude: 64.4235, longitude: -173.2258)
        let russia = try XCTUnwrap(AtlasBorders.border(around: [provideniya], level: .countries))
        XCTAssertEqual(russia.name, "Russia")
        let rect = AtlasShareCard.mapRect(for: [provideniya], level: .countries, border: russia)
        XCTAssertLessThan(rect.width, MKMapSize.world.width / 10)
    }
}
