import XCTest
@testable import FogOfWalk

final class USStateTests: XCTestCase {

    func testTableHasExactlyFiftyStates() {
        XCTAssertEqual(USState.abbreviationToFullName.count, 50)
        XCTAssertEqual(USState.allFullNames.count, 50)
        XCTAssertEqual(USState.count, 50)
    }

    func testAbbreviationResolvesToFullName() {
        XCTAssertEqual(USState.canonicalFullName(for: "NY"), "New York")
        XCTAssertEqual(USState.canonicalFullName(for: "ca"), "California")
    }

    func testFullNameIsCaseInsensitiveMatch() {
        XCTAssertEqual(USState.canonicalFullName(for: "texas"), "Texas")
        XCTAssertEqual(USState.canonicalFullName(for: "Texas"), "Texas")
    }

    func testOnlyNorthAmericanCoordinatesCouldBeInAState() {
        XCTAssertTrue(USState.couldContain(latitude: 37.77, longitude: -122.42))    // San Francisco
        XCTAssertTrue(USState.couldContain(latitude: 21.31, longitude: -157.86))    // Honolulu
        XCTAssertTrue(USState.couldContain(latitude: 71.29, longitude: -156.79))    // Utqiagvik
        XCTAssertTrue(USState.couldContain(latitude: 44.81, longitude: -66.95))     // Lubec, Maine
        XCTAssertTrue(USState.couldContain(latitude: 52.9, longitude: 172.9))       // Attu, past the date line
        XCTAssertFalse(USState.couldContain(latitude: -31.95, longitude: 115.86),
                       "Perth is in WA, Western Australia")
        XCTAssertFalse(USState.couldContain(latitude: -27.6, longitude: -48.55),
                       "Florianópolis is in SC, Santa Catarina")
        XCTAssertFalse(USState.couldContain(latitude: 13.08, longitude: 80.27),
                       "Chennai is in TN, Tamil Nadu")
    }

    func testUnrecognizedValueReturnsNil() {
        XCTAssertNil(USState.canonicalFullName(for: "Ontario"))
        XCTAssertNil(USState.canonicalFullName(for: ""))
        XCTAssertNil(USState.canonicalFullName(for: "Unknown"))
    }
}
