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

    /// Ordered runs of cells. A chain ends at a loose end or a junction, a closed loop repeats
    /// its first cell last, and a lone cell is a chain of one.
    static func chains(of cells: [CellID]) -> [[CellID]] {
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
        var result: [[CellID]] = []
        func walk(from start: CellID, to first: CellID) {
            var run = [start, first]
            usedEdges.insert(Edge(start, first))
            var current = first
            while links[current]?.count == 2,
                  let next = links[current]?.first(where: { !usedEdges.contains(Edge(current, $0)) }) {
                usedEdges.insert(Edge(current, next))
                run.append(next)
                current = next
            }
            result.append(run)
        }
        for cell in set.sorted(by: Self.ordered) {
            let around = links[cell] ?? []
            if around.isEmpty { result.append([cell]) }
            guard around.count != 2 else { continue }
            for next in around.sorted(by: Self.ordered) where !usedEdges.contains(Edge(cell, next)) {
                walk(from: cell, to: next)
            }
        }
        for cell in set.sorted(by: Self.ordered) {
            for next in (links[cell] ?? []).sorted(by: Self.ordered)
            where !usedEdges.contains(Edge(cell, next)) {
                walk(from: cell, to: next)
            }
        }
        return result
    }

    /// Joins each loose end to the nearest other loose end within `maxBridgeCells`.
    private static func bridgeGaps(in set: Set<CellID>, links: inout [CellID: Set<CellID>]) {
        let reach = maxBridgeCells
        for cell in set.sorted(by: ordered) where (links[cell]?.count ?? 0) <= 1 {
            var best: (cell: CellID, distance: Int32)?
            for dy in -reach...reach {
                for dx in -reach...reach where max(abs(dx), abs(dy)) == reach {
                    let other = CellID(x: cell.x &+ dx, y: cell.y &+ dy)
                    guard set.contains(other), (links[other]?.count ?? 0) <= 1 else { continue }
                    let distance = dx * dx + dy * dy
                    if best == nil || distance < best!.distance { best = (other, distance) }
                }
            }
            // A loose end that already has a link must not close back onto its own chain.
            if let other = best?.cell, links[cell] == nil || !connected(cell, other, in: links) {
                links[cell, default: []].insert(other)
                links[other, default: []].insert(cell)
            }
        }
    }

    /// Whether `a` and `b` are already joined by a run of links.
    private static func connected(_ a: CellID, _ b: CellID, in links: [CellID: Set<CellID>]) -> Bool {
        var seen: Set<CellID> = [a]
        var queue = [a]
        while let cell = queue.popLast() {
            if cell == b { return true }
            for next in links[cell] ?? [] where seen.insert(next).inserted { queue.append(next) }
        }
        return false
    }

    /// A path through `points`: a quadratic B-spline whose corners are cut at the midpoints of
    /// each pair, after one relaxation pass that evens out the staircase. The ends stay on
    /// their cells. A curve point depends only on the few points around it, so tiles drawn
    /// separately agree on where the line runs.
    static func path(through points: [CGPoint]) -> CGPath {
        let path = CGMutablePath()
        guard let first = points.first else { return path }
        guard points.count > 1 else {
            path.move(to: first)
            path.addLine(to: first)
            return path
        }

        let closed = points.count > 3 && points.first == points.last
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

    private static func ordered(_ a: CellID, _ b: CellID) -> Bool {
        a.x != b.x ? a.x < b.x : a.y < b.y
    }
}
