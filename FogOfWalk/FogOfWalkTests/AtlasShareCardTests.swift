import XCTest
import MapKit
@testable import FogOfWalk

@MainActor
final class AtlasShareCardTests: XCTestCase {

    private let locale = Locale(identifier: "en_US")
    private let utc = TimeZone(identifier: "UTC")!

    private func place(_ level: AtlasLevel, _ name: String, areas: Int, squareKilometers: Double,
                       states: Int = 0, cities: Int = 0, firstVisit: Date? = nil) -> AtlasPlace {
        AtlasPlace(level: level, name: name, key: name, cellIndices: Array(0..<areas), firstVisit: firstVisit,
                   squareKilometers: squareKilometers, days: 1, stateCount: states, cityCount: cities)
    }

    private func cellID(latitude: Double, longitude: Double) -> CellID {
        GridMath.cellID(for: CLLocationCoordinate2D(latitude: latitude, longitude: longitude))
    }

    // MARK: - Caption

    func testCaptionNamesThePlaceItsAreasAndFirstVisit() {
        let march2025 = Date(timeIntervalSince1970: 1_741_780_800)   // 12 Mar 2025, 12:00 UTC
        let country = AtlasShareCard.caption(
            for: place(.countries, "United States", areas: 18_452, squareKilometers: 36.42,
                       states: 11, cities: 37, firstVisit: march2025),
            locale: locale, timeZone: utc)
        XCTAssertEqual(country, AtlasShareCaption(kicker: "COUNTRY", title: "United States",
                                                  stats: "18,452 areas · 36 km² uncovered",
                                                  detail: "11 states · 37 cities · since Mar 2025"))

        let state = AtlasShareCard.caption(
            for: place(.states, "Oregon", areas: 318, squareKilometers: 0.56, cities: 1, firstVisit: march2025),
            locale: locale, timeZone: utc)
        XCTAssertEqual(state.kicker, "STATE")
        XCTAssertEqual(state.stats, "318 areas · 0.6 km² uncovered")
        XCTAssertEqual(state.detail, "1 city · since Mar 2025")

        let city = AtlasShareCard.caption(for: place(.cities, "Kyoto", areas: 1, squareKilometers: 0.002),
                                          locale: locale, timeZone: utc)
        XCTAssertEqual(city.kicker, "CITY")
        XCTAssertEqual(city.stats, "1 area · <0.1 km² uncovered")
        XCTAssertEqual(city.detail, "", "A city with no dated visit has nothing more to say")
    }

    func testSquareKilometresKeepOneDecimalBelowTen() {
        XCTAssertEqual(AtlasFormat.squareKilometers(0, locale: locale), "0.0 km²")
        XCTAssertEqual(AtlasFormat.squareKilometers(0.0025, locale: locale), "<0.1 km²")
        XCTAssertEqual(AtlasFormat.squareKilometers(0.07, locale: locale), "<0.1 km²")
        XCTAssertEqual(AtlasFormat.squareKilometers(0.1, locale: locale), "0.1 km²")
        XCTAssertEqual(AtlasFormat.squareKilometers(4.64, locale: locale), "4.6 km²")
        XCTAssertEqual(AtlasFormat.squareKilometers(9.96, locale: locale), "10 km²")
        XCTAssertEqual(AtlasFormat.squareKilometers(1234.4, locale: locale), "1,234 km²")
        XCTAssertEqual(AtlasFormat.areas(1, locale: locale), "1 area")
        XCTAssertEqual(AtlasFormat.areas(9240, locale: locale), "9,240 areas")
    }

    // MARK: - Framing

    func testMapRectIsFourByFiveAndHoldsThePlaceAboveTheCaption() {
        // A little wider than tall: 4:5 fits it best.
        let cells = [cellID(latitude: 37.71, longitude: -122.51), cellID(latitude: 37.81, longitude: -122.36)]
        let rect = AtlasShareCard.mapRect(for: cells, level: .cities)
        XCTAssertEqual(rect.height / rect.width, 1.25, accuracy: 0.0001)
        for cell in cells {
            let point = MKMapPoint(GridMath.center(for: cell))
            XCTAssertGreaterThan(point.x, rect.minX)
            XCTAssertLessThan(point.x, rect.maxX)
            let fraction = (point.y - rect.minY) / rect.height
            XCTAssertGreaterThan(fraction, AtlasShareCard.contentTop)
            XCTAssertLessThan(fraction, AtlasShareCard.contentBottom)
        }
    }

    func testOneCellStillGetsAUsefulFrame() {
        let cell = cellID(latitude: 45.52, longitude: -122.68)
        let pointsPerMeter = MKMapPointsPerMeterAtLatitude(45.52)
        for level in AtlasLevel.allCases {
            let rect = AtlasShareCard.mapRect(for: [cell], level: level)
            XCTAssertGreaterThanOrEqual(rect.width / pointsPerMeter,
                                        AtlasShareCard.minimumMeters(for: level) * 0.99)
            XCTAssertTrue(rect.contains(MKMapPoint(GridMath.center(for: cell))))
        }
    }

    func testPlaceAcrossTheDateLineStaysTogether() {
        let cells = [cellID(latitude: -17, longitude: 179.95), cellID(latitude: -17, longitude: -179.95)]
        let box = AtlasGeometry.boundingMapRect(of: AtlasGeometry.mapPoints(for: cells))
        XCTAssertLessThan(box.width, MKMapSize.world.width / 1000,
                          "Two cells 0.1° apart across the date line are neighbours, not a world apart")
    }

    // MARK: - Drawing

    func testFogCoversTheMapExceptOverVisitedCells() throws {
        let white = UIGraphicsImageRenderer(size: AtlasShareCard.size).image { context in
            UIColor.white.setFill()
            context.fill(CGRect(origin: .zero, size: AtlasShareCard.size))
        }
        let caption = AtlasShareCaption(kicker: "CITY", title: "Springfield", stats: "1 area", detail: "")
        let visited = CGPoint(x: 200, y: 200)
        let image = AtlasShareCard.render(map: white, cellPoints: [visited], cellSize: 4, caption: caption)
        let pixels = try XCTUnwrap(image.cgImage)

        XCTAssertEqual(pixels.width, 1080)
        XCTAssertEqual(pixels.height, 1350)
        let scale = AtlasShareCard.scale
        let clear = pixelColor(at: CGPoint(x: visited.x * scale, y: visited.y * scale), in: pixels)
        XCTAssertGreaterThan(clear.r, 245, "The map shows through over a visited cell")
        let fogged = pixelColor(at: CGPoint(x: 400 * scale, y: 300 * scale), in: pixels)
        XCTAssertLessThan(fogged.r, 120, "Unvisited ground stays under dark fog")
        XCTAssertGreaterThan(fogged.b, fogged.r, "Dusk fog is blue-grey")
    }

    func testATallImageKeepsTheCaptionAtTheBottom() throws {
        let caption = AtlasShareCaption(kicker: "STATE", title: "Springfield", stats: "1 area", detail: "")
        let image = AtlasShareCard.render(map: nil, cellPoints: [], cellSize: 0, caption: caption,
                                          size: AtlasShareCard.tallSize)
        let pixels = try XCTUnwrap(image.cgImage)
        XCTAssertEqual(pixels.width, 1080)
        XCTAssertEqual(pixels.height, 1920)
        let band = AtlasShareCard.contentBand(for: AtlasShareCard.tallSize)
        let portrait = AtlasShareCard.size.height
        XCTAssertEqual((1 - band.bottom) * 960, (1 - AtlasShareCard.contentBottom) * portrait, accuracy: 0.001,
                       "The caption keeps its height")
        XCTAssertEqual(band.top * 960, AtlasShareCard.contentTop * portrait, accuracy: 0.001)
    }

    func testEachShapeOfPlaceGetsTheImageItFillsMost() {
        XCTAssertEqual(AtlasShareCard.size(forGroundAspect: 0.52), AtlasShareCard.tallSize, "New Jersey")
        XCTAssertEqual(AtlasShareCard.size(forGroundAspect: 1.0), AtlasShareCard.uprightSize, "France")
        XCTAssertEqual(AtlasShareCard.size(forGroundAspect: 1.3), AtlasShareCard.size, "New York")
        XCTAssertEqual(AtlasShareCard.size(forGroundAspect: 1.56), AtlasShareCard.wideSize, "Pennsylvania")
        XCTAssertEqual(AtlasShareCard.size(forGroundAspect: 4.1), AtlasShareCard.wideSize, "Tennessee")
    }

    func testAWideImageIsSixteenByNineWithAShortCaptionBand() throws {
        let caption = AtlasShareCaption(kicker: "STATE", title: "Pennsylvania", stats: "1,234 areas · 56.7 km² uncovered",
                                        detail: "12 cities · since Mar 2024")
        let image = AtlasShareCard.render(map: nil, cellPoints: [], cellSize: 0, caption: caption,
                                          size: AtlasShareCard.wideSize)
        let pixels = try XCTUnwrap(image.cgImage)
        XCTAssertEqual(pixels.width, 1920)
        XCTAssertEqual(pixels.height, 1080)
        let band = AtlasShareCard.contentBand(for: AtlasShareCard.wideSize)
        XCTAssertEqual(band.top, 0, "The wordmark is in the caption, so the place can reach the top")
        XCTAssertEqual((1 - band.bottom) * 540, AtlasShareCard.wideCaptionHeight, accuracy: 0.001)
    }

    func testALookCanShowADifferentMapInTheClearings() throws {
        func map(_ color: UIColor) -> UIImage {
            UIGraphicsImageRenderer(size: AtlasShareCard.size).image { context in
                color.setFill()
                context.fill(CGRect(origin: .zero, size: AtlasShareCard.size))
            }
        }
        let caption = AtlasShareCaption(kicker: "CITY", title: "Springfield", stats: "1 area", detail: "")
        let visited = CGPoint(x: 200, y: 200)
        let image = AtlasShareCard.render(map: map(.black), clearedMap: map(.red), cellPoints: [visited],
                                          cellSize: 4, caption: caption, style: .satelliteNight)
        let pixels = try XCTUnwrap(image.cgImage)
        let scale = AtlasShareCard.scale
        let clear = pixelColor(at: CGPoint(x: visited.x * scale, y: visited.y * scale), in: pixels)
        XCTAssertGreaterThan(clear.r, 245, "The clearing shows the second map")
        XCTAssertLessThan(clear.g, 10)
        let fogged = pixelColor(at: CGPoint(x: 400 * scale, y: 300 * scale), in: pixels)
        XCTAssertLessThan(fogged.r, 60, "Away from the clearing the first map stays under fog")
    }

    func testDrainingTheColourLeavesGrey() throws {
        let red = UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4)).image { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
        }
        let grey = try XCTUnwrap(AtlasShareCard.adjusted(red, saturation: 0).cgImage)
        let pixel = pixelColor(at: CGPoint(x: 1, y: 1), in: grey)
        XCTAssertEqual(Int(pixel.r), Int(pixel.g), accuracy: 3)
        XCTAssertEqual(Int(pixel.g), Int(pixel.b), accuracy: 3)
        XCTAssertTrue(AtlasShareCard.adjusted(red, saturation: 1) === red, "Nothing to do at full strength")
    }

    func testEachLookWritesItsOwnFile() throws {
        let image = UIGraphicsImageRenderer(size: CGSize(width: 4, height: 5)).image { _ in }
        let urls = try AtlasShareStyle.allCases.map {
            try XCTUnwrap(AtlasShareCard.write(image, named: "Springfield", style: $0))
        }
        XCTAssertEqual(Set(urls).count, AtlasShareStyle.allCases.count)
        XCTAssertEqual(Set(urls.map(\.lastPathComponent)), ["Springfield - Fog of Walk.jpg"])
    }

    func testPlacesThatShareANameWriteTheirOwnFiles() throws {
        let image = UIGraphicsImageRenderer(size: CGSize(width: 4, height: 5)).image { _ in }
        let oregon = try XCTUnwrap(AtlasShareCard.write(image, named: "Portland", placeID: "cities/Portland|OR|US"))
        let maine = try XCTUnwrap(AtlasShareCard.write(image, named: "Portland", placeID: "cities/Portland|ME|US"))
        XCTAssertNotEqual(oregon, maine)
        XCTAssertEqual(oregon.lastPathComponent, "Portland - Fog of Walk.jpg")
        XCTAssertEqual(maine.lastPathComponent, "Portland - Fog of Walk.jpg")
    }

    func testRegionalImagesGetLargerClearings() {
        XCTAssertGreaterThan(AtlasShareCard.clearingRadius(cellSize: 0.1),
                             AtlasShareCard.clearingRadius(cellSize: 1))
        XCTAssertEqual(AtlasShareCard.clearingRadius(cellSize: 10), 14.4, accuracy: 0.001,
                       "Close in, a clearing follows the cell's real size")
    }

    func testFootprintDrawsExploredCellsOnFog() throws {
        let image = AtlasFootprint.image(cells: [CellID(x: 0, y: 0)], isDark: false, scale: 1)
        let pixels = try XCTUnwrap(image.cgImage)
        let centre = pixelColor(at: CGPoint(x: pixels.width / 2, y: pixels.height / 2), in: pixels)
        XCTAssertGreaterThan(centre.r, 245)
        XCTAssertGreaterThan(centre.b, 245, "An explored cell is white")
        let corner = pixelColor(at: CGPoint(x: 2, y: 2), in: pixels)
        XCTAssertEqual(Int(corner.r), 169, accuracy: 3, "The rest is fog")
    }

    func testFootprintOverAMapClearsTheFogOverExploredCells() throws {
        let white = UIGraphicsImageRenderer(size: AtlasFootprint.size).image { context in
            UIColor.white.setFill()
            context.fill(CGRect(origin: .zero, size: AtlasFootprint.size))
        }
        let image = AtlasFootprint.image(cells: [CellID(x: 0, y: 0)], isDark: false, map: white, scale: 1)
        let pixels = try XCTUnwrap(image.cgImage)
        let centre = CGPoint(x: pixels.width / 2, y: pixels.height / 2)
        XCTAssertGreaterThan(pixelColor(at: centre, in: pixels).r, 245, "The map shows through an explored cell")
        let corner = pixelColor(at: CGPoint(x: 2, y: 2), in: pixels)
        XCTAssertLessThan(corner.r, 120, "Unvisited ground stays under dark fog")
        XCTAssertGreaterThan(corner.b, corner.r, "The Original fog is dark blue")
    }

    func testFootprintLayoutCentresThePlaceInItsMapRect() throws {
        let cells = [CellID(x: 0, y: 0), CellID(x: 40, y: 10)]
        let layout = try XCTUnwrap(AtlasFootprint.layout(of: cells))
        let size = AtlasFootprint.size
        XCTAssertEqual(layout.mapRect.width / layout.mapRect.height, Double(size.width / size.height), accuracy: 0.0001)
        for (cell, centre) in zip(cells, layout.centres) {
            let point = MKMapPoint(GridMath.center(for: cell))
            XCTAssertEqual((point.x - layout.mapRect.minX) / layout.mapRect.width, Double(centre.x / size.width),
                           accuracy: 0.0001, "A cell is drawn where the map picture shows it")
            XCTAssertEqual((point.y - layout.mapRect.minY) / layout.mapRect.height, Double(centre.y / size.height),
                           accuracy: 0.0001)
        }
        XCTAssertNil(AtlasFootprint.layout(of: []))
    }

    func testImageFileIsNamedAfterThePlace() throws {
        let image = UIGraphicsImageRenderer(size: CGSize(width: 4, height: 5)).image { _ in }
        let url = try XCTUnwrap(AtlasShareCard.write(image, named: "Winston/Salem"))
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        XCTAssertEqual(url.lastPathComponent, "Winston Salem - Fog of Walk.jpg")
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
    }
}
