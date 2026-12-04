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

    // MARK: - By Location list cap

    // Regression: the By Location section rendered every locality row, so a busy
    // period made the stats sheet grow very long. The list now caps at
    // DiscoveryStatsView.localityRowLimit rows behind a Show More / Show Less button.
    func testByLocationListCapsAtRowLimitWhileCollapsed() {
        let all = stats(15)
        let visible = DiscoveryStatsView.visibleLocalities(all, showAll: false)
        XCTAssertEqual(visible.count, DiscoveryStatsView.localityRowLimit)
        XCTAssertEqual(visible.map(\.name),
                       Array(all.prefix(DiscoveryStatsView.localityRowLimit)).map(\.name))
    }

    func testByLocationListShowsEveryRowWhenExpanded() {
        let all = stats(15)
        let visible = DiscoveryStatsView.visibleLocalities(all, showAll: true)
        XCTAssertEqual(visible.count, all.count)
        XCTAssertEqual(visible.map(\.name), all.map(\.name))
    }

    func testShortByLocationListIsNotCut() {
        let all = stats(4)
        XCTAssertEqual(DiscoveryStatsView.visibleLocalities(all, showAll: false).map(\.name),
                       all.map(\.name))
    }

    func testEmptyByLocationListStaysEmpty() {
        XCTAssertTrue(DiscoveryStatsView.visibleLocalities([], showAll: false).isEmpty)
        XCTAssertTrue(DiscoveryStatsView.visibleLocalities([], showAll: true).isEmpty)
    }

    func testShowMoreButtonAppearsOnlyPastRowLimit() {
        XCTAssertFalse(DiscoveryStatsView.needsShowMoreButton([]))
        XCTAssertFalse(DiscoveryStatsView.needsShowMoreButton(
            stats(DiscoveryStatsView.localityRowLimit)))
        XCTAssertTrue(DiscoveryStatsView.needsShowMoreButton(
            stats(DiscoveryStatsView.localityRowLimit + 1)))
    }
}