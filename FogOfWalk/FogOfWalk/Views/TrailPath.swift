import CoreGraphics
import CoreLocation

// MARK: - TrailPath

/// The line Trail draws through today's cells. Cells only record which 50 m squares a walk
/// touched, so joining their centres gives a staircase and leaves holes where a location
/// sample was missed. This links the cells into chains, bridges one-cell gaps, and rounds
/// the chains into a smooth curve. Pure geometry, so tests can check it without rendering.
enum TrailPath {

    /// Farthest apart, in cells, that two loose ends are still joined: a gap of one missing cell.
    static let maxBridgeCells: Int32 = 2

    /// How far an interior point moves toward the average of its neighbours before the curve
    /// is fitted. Zero keeps the curve through the cell centres.
    static let relaxation: CGFloat = 0.5

    /// How far from a cell, in cells, the trail looks when deciding how that cell is drawn: a
    /// loose end is found from the links of cells one or two away, and a bridge reaches two more.
    /// `reachPoints` reads this many cells past a tile, so adjacent tiles draw the same line
    /// except in rare layouts that depend on cells farther out.
    static let contextCells: Int32 = maxBridgeCells + 2

    /// An ordered run of cells. It ends at a loose end or a junction. `isLoop` marks a run that
    /// closes on itself with no end to anchor (its first cell repeats last); a run that leaves
    /// a junction and returns to it is not a loop, so it stays attached there.
    struct Chain: Equatable {
        var cells: [CellID]
        var isLoop = false
    }

    /// Today's cells as chains. A lone cell is a chain of one.
    static func chains(of cells: [CellID]) -> [Chain] {
        let set = Set(cells)
        var links: [CellID: Set<CellID>] = [:]
        func link(_ a: CellID, _ b: CellID) {
            links[a, default: []].insert(b)
            links[b, default: []].insert(a)
        }
        for cell in set {
            func at(_ dx: Int32, _ dy: Int32) -> CellID { CellID(x: cell.x &+ dx, y: cell.y &+ dy) }
            // Orthogonal neighbours always join; a diagonal joins only when no orthogonal cell
            // links the pair, so a straight walk does not draw a ladder of triangles.
            if set.contains(at(1, 0)) { link(cell, at(1, 0)) }
            if set.contains(at(0, 1)) { link(cell, at(0, 1)) }
            for dy: Int32 in [1, -1] where set.contains(at(1, dy))
                && !set.contains(at(1, 0)) && !set.contains(at(0, dy)) {
                link(cell, at(1, dy))
            }
        }
        bridgeGaps(in: set, links: &links)

        // Walk from every loose end and junction along the cells between, then pick up loops.
        var usedEdges = Set<Edge>()
        var result: [Chain] = []
        func walk(from start: CellID, to first: CellID, loop: Bool = false) {
            var run = [start, first]
            usedEdges.insert(Edge(start, first))
            var current = first
            while links[current]?.count == 2,
                  let next = links[current]?.first(where: { !usedEdges.contains(Edge(current, $0)) }) {
                usedEdges.insert(Edge(current, next))
                run.append(next)
                current = next
            }
            result.append(Chain(cells: run, isLoop: loop))
        }
        for cell in set.sorted(by: Self.ordered) {
            let around = links[cell] ?? []
            if around.isEmpty { result.append(Chain(cells: [cell])) }
            guard around.count != 2 else { continue }
            for next in around.sorted(by: Self.ordered) where !usedEdges.contains(Edge(cell, next)) {
                walk(from: cell, to: next)
            }
        }
        for cell in set.sorted(by: Self.ordered) {
            for next in (links[cell] ?? []).sorted(by: Self.ordered)
            where !usedEdges.contains(Edge(cell, next)) {
                walk(from: cell, to: next, loop: true)
            }
        }
        return result
    }

    /// Joins two loose ends within `maxBridgeCells` of each other when each is the other's
    /// nearest. A loose end is a cell with at most one link before any bridge is added. Taking
    /// only mutual pairs is independent of the order cells are visited and of the rest of the
    /// walk, so tiles that read different amounts of it still agree.
    private static func bridgeGaps(in set: Set<CellID>, links: inout [CellID: Set<CellID>]) {
        let reach = maxBridgeCells
        let loose = set.filter { (links[$0]?.count ?? 0) <= 1 }
        var nearest: [CellID: CellID] = [:]
        for cell in loose {
            var best: (cell: CellID, distance: Int32)?
            for dy in -reach...reach {
                for dx in -reach...reach where max(abs(dx), abs(dy)) == reach {
                    let other = CellID(x: cell.x &+ dx, y: cell.y &+ dy)
                    guard loose.contains(other), !near(cell, other, in: links) else { continue }
                    let distance = dx * dx + dy * dy
                    if best == nil || distance < best!.distance { best = (other, distance) }
                }
            }
            nearest[cell] = best?.cell
        }
        for (cell, other) in nearest where nearest[other] == cell {
            links[cell, default: []].insert(other)
            links[other, default: []].insert(cell)
        }
    }

    /// Whether `a` reaches `b` along at most three links. Ends already that close are one
    /// walk's own turn or the arms of a junction, not a gap to bridge.
    private static func near(_ a: CellID, _ b: CellID, in links: [CellID: Set<CellID>]) -> Bool {
        var frontier: Set<CellID> = [a]
        var seen = frontier
        for _ in 0..<3 {
            frontier = Set(frontier.flatMap { links[$0] ?? [] }).subtracting(seen)
            if frontier.contains(b) { return true }
            seen.formUnion(frontier)
        }
        return false
    }

    /// A path through `points`: a quadratic B-spline whose corners are cut at the midpoints of
    /// each pair (`closed` joins the last point back to the first), after one relaxation pass that evens out the staircase. The ends stay on
    /// their cells. A curve point depends only on the few points around it, so tiles drawn
    /// separately agree on where the line runs.
    static func path(through points: [CGPoint], closed: Bool = false) -> CGPath {
        let path = CGMutablePath()
        guard let first = points.first else { return path }
        guard points.count > 1 else {
            path.move(to: first)
            path.addLine(to: first)
            return path
        }

        let closed = closed && points.count > 3 && points.first == points.last
        var p = closed ? Array(points.dropLast()) : points
        let n = p.count
        if n > 2 {
            let before = p
            for i in 0..<n where closed || (i > 0 && i < n - 1) {
                let a = before[(i + n - 1) % n], b = before[(i + 1) % n]
                p[i].x += ((a.x + b.x) / 2 - before[i].x) * relaxation
                p[i].y += ((a.y + b.y) / 2 - before[i].y) * relaxation
            }
        }
        func mid(_ a: CGPoint, _ b: CGPoint) -> CGPoint { CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2) }

        if closed {
            path.move(to: mid(p[n - 1], p[0]))
            for i in 0..<n { path.addQuadCurve(to: mid(p[i], p[(i + 1) % n]), control: p[i]) }
            path.closeSubpath()
        } else if n == 2 {
            path.move(to: p[0])
            path.addLine(to: p[1])
        } else {
            path.move(to: p[0])
            path.addLine(to: mid(p[0], p[1]))
            for i in 1..<(n - 1) { path.addQuadCurve(to: mid(p[i], p[i + 1]), control: p[i]) }
            path.addLine(to: p[n - 1])
        }
        return path
    }

    // MARK: Helpers

    private struct Edge: Hashable {
        let a: CellID, b: CellID
        init(_ first: CellID, _ second: CellID) {
            (a, b) = TrailPath.ordered(first, second) ? (first, second) : (second, first)
        }
    }

    nonisolated private static func ordered(_ a: CellID, _ b: CellID) -> Bool {
        a.x != b.x ? a.x < b.x : a.y < b.y
    }
}
