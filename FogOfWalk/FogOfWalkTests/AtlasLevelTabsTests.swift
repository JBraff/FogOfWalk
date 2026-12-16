import XCTest
import SwiftUI
@testable import FogOfWalk

@MainActor
final class AtlasLevelTabsTests: XCTestCase {

    /// The atlas content width on a 393-point-wide phone (16-point margins).
    private let rowWidth: CGFloat = 361

    private func height(of view: some View, width: CGFloat) -> CGFloat {
        let host = UIHostingController(rootView: view)
        return host.sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude)).height
    }

    private func oneLineHeight(_ size: DynamicTypeSize) -> CGFloat {
        height(of: Text("Countries · 5")
                    .font(.callout.weight(.semibold))
                    .padding(.vertical, 6)
                    .dynamicTypeSize(size),
               width: .greatestFiniteMagnitude)
    }

    // Regression: at a larger text size "Countries · 5" wrapped onto a second line, out of
    // line with the other tabs.
    func testLabelsStayOnOneLineAtLargeTextSizes() {
        let counts: [AtlasLevel: Int] = [.cities: 310, .states: 5, .countries: 5]
        for size: DynamicTypeSize in [.large, .xxLarge, .xxxLarge, .accessibility2] {
            let tabs = AtlasLevelTabs(counts: counts, selection: .cities, onSelect: { _ in })
                .dynamicTypeSize(size)
            XCTAssertEqual(height(of: tabs, width: rowWidth), oneLineHeight(size), accuracy: 1,
                           "tabs wrapped at \(size)")
        }
    }
}
