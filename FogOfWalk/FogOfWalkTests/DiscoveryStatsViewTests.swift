import XCTest
import MapKit
@testable import FogOfWalk

@MainActor
final class DiscoveryStatsViewTests: XCTestCase {

    private func stat(_ name: String, _ count: Int) -> LocalityStats {
        LocalityStats(name: name, count: count,
                      center: CLLocationCoordinate2D(latitude: 0, longitude: 0),
                      span: MKCoordinateSpan(latitudeDelta: 1, longitudeDelta: 1))
    }

    /// `count` stats sorted by count descending, like the model's locality lists.
    private func stats(_ count: Int) -> [LocalityStats] {
        (0..<count).map { stat("Area \($0)", count - $0) }
    }

    // MARK: - Tabs

    // Settings has no button on the map, so the stats sheet's tabs, built from these cases,
    // are its only way in.
    func testSheetTabsAreAtlasStatsAndSettings() {
        XCTAssertEqual(StatsScreen.allCases, [.atlas, .stats, .settings])
        XCTAssertEqual(StatsScreen.allCases.map(\.title), ["Atlas", "Stats", "Settings"])
        XCTAssertEqual(Set(StatsScreen.allCases.map(\.systemImage)).count, StatsScreen.allCases.count)
    }

    // MARK: - By Location list cap

    // Regression: the By Location section rendered every locality row, so a busy
    // period made the stats sheet grow very long. The By Location, States and Countries
    // lists now cap at LocalityRowList.rowLimit rows behind a Show More / Show Less button.
    func testByLocationListCapsAtRowLimitWhileCollapsed() {
        let all = stats(15)
        let visible = LocalityRowList.visibleRows(all, showAll: false)
        XCTAssertEqual(visible.count, LocalityRowList.rowLimit)
        XCTAssertEqual(visible.map(\.name),
                       Array(all.prefix(LocalityRowList.rowLimit)).map(\.name))
    }

    func testByLocationListShowsEveryRowWhenExpanded() {
        let all = stats(15)
        let visible = LocalityRowList.visibleRows(all, showAll: true)
        XCTAssertEqual(visible.count, all.count)
        XCTAssertEqual(visible.map(\.name), all.map(\.name))
    }

    func testShortByLocationListIsNotCut() {
        let all = stats(4)
        XCTAssertEqual(LocalityRowList.visibleRows(all, showAll: false).map(\.name),
                       all.map(\.name))
    }

    func testEmptyByLocationListStaysEmpty() {
        XCTAssertTrue(LocalityRowList.visibleRows([], showAll: false).isEmpty)
        XCTAssertTrue(LocalityRowList.visibleRows([], showAll: true).isEmpty)
    }

    func testShowMoreButtonAppearsOnlyPastRowLimit() {
        XCTAssertFalse(LocalityRowList.needsShowMoreButton([]))
        XCTAssertFalse(LocalityRowList.needsShowMoreButton(
            stats(LocalityRowList.rowLimit)))
        XCTAssertTrue(LocalityRowList.needsShowMoreButton(
            stats(LocalityRowList.rowLimit + 1)))
    }

    func testButtonTitleCountsHiddenRows() {
        XCTAssertEqual(LocalityRowList.buttonTitle(rowCount: LocalityRowList.rowLimit + 5, showAll: false),
                       "Show 5 More")
        XCTAssertEqual(LocalityRowList.buttonTitle(rowCount: LocalityRowList.rowLimit + 5, showAll: true),
                       "Show Less")
    }
}
