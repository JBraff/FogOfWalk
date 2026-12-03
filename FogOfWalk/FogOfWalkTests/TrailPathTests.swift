import XCTest
import CoreGraphics
@testable import FogOfWalk

/// The geometry behind the Trail style: how today's cells link into chains, which gaps are
/// bridged, and how much the curve straightens a staircase.
final class TrailPathTests: XCTestCase {

    func cell(_ x: Int32, _ y: Int32) -> CellID { CellID(x: x, y: y) }

    func testStraightWalkIsOneOrderedChain() {
        let chains = TrailPath.chains(of: (0..<5).map { cell($0, 0) })
        XCTAssertEqual(chains.count, 1)
        XCTAssertTrue(chains[0] == (0..<5).map { cell($0, 0) } || chains[0] == (0..<5).reversed().map { cell($0, 0) })
    }

    func testLoneCellIsAChainOfOne() {
        XCTAssertEqual(TrailPath.chains(of: [cell(3, 3)]), [[cell(3, 3)]])
    }

    func testOneMissingCellIsBridged() {
        for far in [cell(2, 0), cell(2, 1), cell(2, 2)] {
            let chains = TrailPath.chains(of: [cell(0, 0), far])
            XCTAssertEqual(chains.count, 1, "A gap of one cell to \(far) joins the walk")
            XCTAssertEqual(Set(chains[0]), [cell(0, 0), far])
        }
    }

    func testBridgeJoinsTwoWalksAtTheirLooseEnds() {
        let cells = [cell(0, 0), cell(1, 0), cell(3, 0), cell(4, 0)]
        let chains = TrailPath.chains(of: cells)
        XCTAssertEqual(chains.count, 1)
        XCTAssertEqual(chains[0].count, 4)
    }

    func testWiderGapsAreLeftOpen() {
        XCTAssertEqual(TrailPath.chains(of: [cell(0, 0), cell(3, 0)]).count, 2)
    }

    func testBridgeDoesNotCloseAWalkOntoItself() {
        // A U shape whose ends are two cells apart stays open.
        let cells = [cell(0, 0), cell(0, 1), cell(1, 1), cell(2, 1), cell(2, 0)]
        let chains = TrailPath.chains(of: cells)
        XCTAssertEqual(chains.count, 1)
        XCTAssertEqual(chains[0].count, 5)
    }

    func testJunctionSplitsChainsAndKeepsEveryCell() {
        // A T: bar along y = 0, stem up from the middle.
        let cells = [cell(0, 0), cell(1, 0), cell(2, 0), cell(1, 1), cell(1, 2)]
        let chains = TrailPath.chains(of: cells)
        XCTAssertEqual(chains.count, 3)
        XCTAssertEqual(Set(chains.flatMap { $0 }), Set(cells))
        XCTAssertTrue(chains.allSatisfy { $0.contains(cell(1, 0)) }, "Every arm ends at the junction")
    }

    func testRingIsOneClosedChain() {
        let ring = [cell(0, 0), cell(1, 0), cell(2, 0), cell(2, 1), cell(2, 2),
                    cell(1, 2), cell(0, 2), cell(0, 1)]
        let chains = TrailPath.chains(of: ring)
        XCTAssertEqual(chains.count, 1)
        XCTAssertEqual(chains[0].first, chains[0].last)
        XCTAssertEqual(Set(chains[0]), Set(ring))
    }

    /// A walk heading north-east leaves a staircase of cells. The curve must wander far less
    /// from the true heading than the line through the cell centres does.
    func testCurveStraightensAStaircase() {
        var cells: [CellID] = []
        for i in 0..<8 { cells += [cell(Int32(i), Int32(i)), cell(Int32(i) + 1, Int32(i))] }
        let chain = TrailPath.chains(of: cells)[0]
        let points = chain.map { CGPoint(x: CGFloat($0.x) * 100, y: CGFloat($0.y) * 100) }

        // Distance from the line through the middle of the staircase.
        func offLine(_ p: CGPoint) -> CGFloat { abs((p.x - 50) - p.y) / 2.0.squareRoot() }
        let rawWander = points.map(offLine).max()!
        let curve = TrailPath.path(through: points)
        var samples: [CGPoint] = []
        curve.applyWithBlock { element in
            let e = element.pointee
            if e.type == .addQuadCurveToPoint { samples.append(e.points[1]) }
        }
        let interior = samples.dropFirst(2).dropLast(2)
        XCTAssertFalse(interior.isEmpty)
        let curveWander = interior.map(offLine).max()!
        XCTAssertLessThan(curveWander, rawWander * 0.4, "raw \(rawWander), curve \(curveWander)")
    }

    func testCurveEndsOnTheirCells() {
        let points = [CGPoint(x: 0, y: 0), CGPoint(x: 100, y: 0), CGPoint(x: 100, y: 100)]
        let box = TrailPath.path(through: points).boundingBoxOfPath
        XCTAssertEqual(box.minX, 0, accuracy: 0.01)
        XCTAssertEqual(box.maxY, 100, accuracy: 0.01)
    }
}
