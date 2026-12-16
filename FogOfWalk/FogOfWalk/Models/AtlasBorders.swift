import Foundation
import MapKit

/// A country's or US state's outline, from Natural Earth (public domain).
struct AtlasBorder {
    let level: AtlasLevel
    let name: String
    /// Closed rings, outer edges and holes alike.
    let rings: [[MKMapPoint]]
    let ringBoxes: [MKMapRect]
    /// The ring enclosing the most ground: a country's mainland rather than its islands.
    let mainRing: Int

    init(level: AtlasLevel, name: String, rings: [[MKMapPoint]]) {
        self.level = level
        self.name = name
        self.rings = rings
        ringBoxes = rings.map { AtlasGeometry.boundingMapRect(of: $0) }
        mainRing = rings.indices.max { Self.area(of: rings[$0]) < Self.area(of: rings[$1]) } ?? 0
    }

    var box: MKMapRect { ringBoxes.reduce(MKMapRect.null) { $0.union($1) } }

    /// Below this width the data is coarser than the place itself (Natural Earth draws
    /// Monaco nearly twice its size, over French towns), so the image is framed around the
    /// ground walked, as for a city, rather than by the border.
    static let smallestFramingMeters = 10_000.0

    /// Whether the border is accurate enough to frame the image.
    var frames: Bool {
        let main = ringBoxes[mainRing]
        return main.origin.distance(to: MKMapPoint(x: main.maxX, y: main.maxY)) >= Self.smallestFramingMeters
    }

    /// How far away a border's main ring may be and still be framed with the ground walked:
    /// Corsica is shown with mainland France, but Hawaii is not shown with the lower 48.
    static let mainRingReachMeters = 500_000.0

    /// The ground to frame around cells within `cellBox`: the rings they are in, and the
    /// main ring unless it is far away.
    func frame(around cellBox: MKMapRect) -> MKMapRect {
        let near = cellBox.insetBy(dx: -1, dy: -1)
        var frame = cellBox
        for box in ringBoxes where box.intersects(near) {
            frame = frame.union(box)
        }
        let main = ringBoxes[mainRing]
        let gap = hypot(max(0, main.minX - frame.maxX, frame.minX - main.maxX),
                        max(0, main.minY - frame.maxY, frame.minY - main.maxY))
        let latitude = MKMapPoint(x: 0, y: cellBox.midY).coordinate.latitude
        if gap <= Self.mainRingReachMeters * MKMapPointsPerMeterAtLatitude(latitude) {
            frame = frame.union(main)
        }
        return frame
    }

    /// Whether `point` is inside: inside an odd number of rings, so a hole is outside.
    func contains(_ point: MKMapPoint) -> Bool {
        var inside = false
        for (ring, box) in zip(rings, ringBoxes) where box.contains(point) {
            var previous = ring[ring.count - 1]
            for current in ring {
                if (current.y > point.y) != (previous.y > point.y),
                   point.x < (previous.x - current.x) * (point.y - current.y) / (previous.y - current.y) + current.x {
                    inside.toggle()
                }
                previous = current
            }
        }
        return inside
    }

    /// The shortest distance from `point` to the outline, in map points.
    func distance(to point: MKMapPoint) -> Double {
        var best = Double.infinity
        for ring in rings {
            var previous = ring[ring.count - 1]
            for current in ring {
                let dx = current.x - previous.x, dy = current.y - previous.y
                let length = dx * dx + dy * dy
                let t = length == 0 ? 0 : max(0, min(1, ((point.x - previous.x) * dx + (point.y - previous.y) * dy) / length))
                best = min(best, hypot(previous.x + t * dx - point.x, previous.y + t * dy - point.y))
                previous = current
            }
        }
        return best
    }

    private static func area(of ring: [MKMapPoint]) -> Double {
        var twice = 0.0
        var previous = ring[ring.count - 1]
        for current in ring {
            twice += previous.x * current.y - current.x * previous.y
            previous = current
        }
        return abs(twice) / 2
    }
}

/// The country and US state outlines bundled as `atlas_borders.bin`, made from Natural Earth
/// by `scripts/make_atlas_borders.py`, whose header describes the format.
enum AtlasBorders {
    /// Loaded when first used; empty if the file is missing or unreadable, and the share
    /// images then fall back to their minimum frames.
    static let bundled: [AtlasBorder] = {
        guard let url = Bundle.main.url(forResource: "atlas_borders", withExtension: "bin"),
              let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return [] }
        return borders(from: data) ?? []
    }()

    /// How far outside every outline a place may lie and still be given the nearest one: the
    /// outlines are simplified, so a harbour or beach can fall just outside.
    static let nearbyMeters = 20_000.0

    static func borders(from data: Data) -> [AtlasBorder]? {
        data.withUnsafeBytes { borders(from: $0) }
    }

    private static func borders(from buffer: UnsafeRawBufferPointer) -> [AtlasBorder]? {
        var reader = Reader(buffer: buffer)
        guard reader.bytes(4).map(Array.init) == Array("FWB1".utf8), let count = reader.uint32() else { return nil }
        var borders: [AtlasBorder] = []
        for _ in 0..<count {
            guard let levelCode = reader.uint8(), let nameLength = reader.uint8(),
                  let nameBytes = reader.bytes(Int(nameLength)), let ringCount = reader.uint32()
            else { return nil }
            var rings: [[MKMapPoint]] = []
            for _ in 0..<ringCount {
                guard let pointCount = reader.uint32(), pointCount >= 3 else { return nil }
                var ring: [MKMapPoint] = []
                ring.reserveCapacity(Int(pointCount))
                for _ in 0..<pointCount {
                    guard let longitude = reader.int32(), let latitude = reader.int32() else { return nil }
                    ring.append(MKMapPoint(CLLocationCoordinate2D(latitude: Double(latitude) / 100_000,
                                                                  longitude: Double(longitude) / 100_000)))
                }
                rings.append(ring)
            }
            guard !rings.isEmpty else { continue }
            let level: AtlasLevel? = switch levelCode {
            case 1: .states
            case 2: .countries
            default: nil
            }
            guard let level else { continue }
            borders.append(AtlasBorder(level: level, name: String(decoding: nameBytes, as: UTF8.self), rings: rings))
        }
        return borders
    }

    /// The state or country holding most of `cells`, or the nearest one when none holds them;
    /// nil for a city or when nothing is near.
    static func border(around cells: [CellID], level: AtlasLevel,
                       in borders: [AtlasBorder] = bundled) -> AtlasBorder? {
        guard level != .cities, !cells.isEmpty else { return nil }
        let candidates = borders.filter { $0.level == level }
        // Up to 25 cells spread through the place are enough to vote.
        let step = max(1, cells.count / 25)
        let samples = stride(from: 0, to: cells.count, by: step).map { MKMapPoint(GridMath.center(for: cells[$0])) }
        var votes = [Int](repeating: 0, count: candidates.count)
        for point in samples {
            if let index = candidates.indices.first(where: { candidates[$0].contains(point) }) {
                votes[index] += 1
            }
        }
        // A tie goes to the first in the file, so the same place always gets the same border.
        if let winner = votes.indices.max(by: { votes[$0] < votes[$1] || (votes[$0] == votes[$1] && $0 > $1) }),
           votes[winner] > 0 {
            return candidates[winner]
        }
        var nearest: (border: AtlasBorder, distance: Double)?
        for point in samples {
            let reach = nearbyMeters * MKMapPointsPerMeterAtLatitude(point.coordinate.latitude)
            for border in candidates where border.box.insetBy(dx: -reach, dy: -reach).contains(point) {
                let distance = border.distance(to: point)
                if distance <= reach, distance < nearest?.distance ?? .infinity {
                    nearest = (border, distance)
                }
            }
        }
        return nearest?.border
    }

    /// Reads the file's little-endian fields in order; nil past the end.
    private struct Reader {
        let buffer: UnsafeRawBufferPointer
        var offset = 0

        mutating func bytes(_ count: Int) -> UnsafeRawBufferPointer? {
            guard offset + count <= buffer.count else { return nil }
            defer { offset += count }
            return UnsafeRawBufferPointer(rebasing: buffer[offset..<offset + count])
        }

        mutating func uint8() -> UInt8? { bytes(1)?.first }

        mutating func uint32() -> UInt32? {
            bytes(4).map { UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self)) }
        }

        mutating func int32() -> Int32? { uint32().map { Int32(bitPattern: $0) } }
    }
}
