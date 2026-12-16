import CoreImage
import MapKit
import UIKit

/// The text on a share image.
struct AtlasShareCaption: Equatable {
    let kicker: String
    let title: String
    let stats: String
    let detail: String
}

/// A look for the share image. Prototype: the share screen offers Original and Vivid; Night
/// and Color stay until the final design settles.
enum AtlasShareStyle: String, CaseIterable, Identifiable {
    /// The light map under dark blue-grey fog.
    case dusk
    /// Satellite pictures with place names and roads, under fog.
    case satellite
    /// The night map under fog, with satellite pictures breaking through where explored.
    case satelliteNight
    /// Satellite pictures under near-black fog, with richer colour in the clearings.
    case satelliteVivid
    /// Satellite pictures in black and white, in colour only where explored.
    case satelliteColor

    var id: Self { self }

    /// The looks the share screen offers, the first by default.
    static let choices: [AtlasShareStyle] = [.satellite, .satelliteVivid]

    var title: String {
        switch self {
        case .dusk:           "Dusk"
        case .satellite:      "Original"
        case .satelliteNight: "Night"
        case .satelliteVivid: "Vivid"
        case .satelliteColor: "Color"
        }
    }

    enum Map {
        case light, dark
        /// Satellite pictures with place names and roads.
        case hybrid
        /// Satellite pictures alone.
        case imagery
    }

    /// The map under the fog.
    var foggedMap: Map {
        switch self {
        case .dusk:           .light
        case .satellite:      .hybrid
        case .satelliteNight: .dark
        case .satelliteVivid, .satelliteColor: .imagery
        }
    }

    /// The map in the clearings.
    var clearedMap: Map {
        switch self {
        case .dusk:      .light
        case .satellite: .hybrid
        case .satelliteNight, .satelliteVivid, .satelliteColor: .imagery
        }
    }

    /// Colour strength of the map under the fog: 1 leaves it alone, 0 is black and white.
    var foggedSaturation: CGFloat {
        self == .satelliteColor ? 0 : 1
    }

    /// Colour strength of the map in the clearings.
    var clearedSaturation: CGFloat {
        switch self {
        case .satelliteVivid: 1.45
        case .satelliteColor: 1.25
        default:              1
        }
    }

    var fogColor: UIColor {
        switch self {
        case .dusk:           UIColor(red: 38 / 255, green: 44 / 255, blue: 62 / 255, alpha: 0.78)
        case .satellite:      UIColor(red: 12 / 255, green: 18 / 255, blue: 38 / 255, alpha: 0.74)
        case .satelliteNight: UIColor(red: 14 / 255, green: 18 / 255, blue: 40 / 255, alpha: 0.5)
        case .satelliteVivid: UIColor(red: 4 / 255, green: 6 / 255, blue: 14 / 255, alpha: 0.86)
        case .satelliteColor: UIColor(red: 20 / 255, green: 22 / 255, blue: 28 / 255, alpha: 0.6)
        }
    }

    /// A glow in the fog around each clearing.
    var rimColor: UIColor? {
        switch self {
        case .dusk:           nil
        case .satellite:      UIColor(red: 0.55, green: 0.87, blue: 1, alpha: 0.55)
        case .satelliteNight, .satelliteColor:
                              UIColor(red: 1, green: 0.78, blue: 0.36, alpha: 0.6)
        case .satelliteVivid: UIColor(white: 1, alpha: 0.5)
        }
    }
}

/// A place's share image: the real map under dark translucent "Dusk" fog, with the areas
/// uncovered showing through and a caption along the bottom. Admin-mode prototype.
enum AtlasShareCard {
    /// 4:5, drawn at `scale` to 1080 × 1350 pixels.
    static let size = CGSize(width: 540, height: 675)
    /// 2:3, 1080 × 1620 pixels, for a place about as tall as it is wide, such as France.
    static let uprightSize = CGSize(width: 540, height: 810)
    /// 9:16, 1080 × 1920 pixels, for a place much taller than wide, such as New Jersey.
    static let tallSize = CGSize(width: 540, height: 960)
    /// 16:9, 1920 × 1080 pixels, for a place much wider than tall, such as Pennsylvania. Its
    /// caption is a shorter band that also holds the wordmark, so the place gets the height.
    static let wideSize = CGSize(width: 960, height: 540)
    /// The shapes an image can take, the most usual first: it wins a tie.
    static let sizes = [size, uprightSize, tallSize, wideSize]
    static let scale: CGFloat = 2

    // MARK: Caption

    static func caption(for place: AtlasPlace, locale: Locale = .current,
                        timeZone: TimeZone = .current) -> AtlasShareCaption {
        let stats = "\(AtlasFormat.areas(place.areaCount, locale: locale)) · "
            + "\(AtlasFormat.squareKilometers(place.squareKilometers, locale: locale)) uncovered"
        var detail: [String] = []
        if place.stateCount > 0 {
            detail.append("\(place.stateCount) \(place.stateCount == 1 ? "state" : "states")")
        }
        if place.cityCount > 0 {
            detail.append("\(place.cityCount) \(place.cityCount == 1 ? "city" : "cities")")
        }
        if let first = place.firstVisit {
            var style = Date.FormatStyle(locale: locale, timeZone: timeZone)
            style = style.month(.abbreviated).year()
            detail.append("since \(first.formatted(style))")
        }
        return AtlasShareCaption(kicker: place.level.kicker, title: place.name, stats: stats,
                                 detail: detail.joined(separator: " · "))
    }

    // MARK: Framing

    /// The part of a 4:5 image's height the place is fitted into: below the wordmark and
    /// above the caption.
    static let contentTop = 0.08
    static let contentBottom = 0.74

    /// Height in points of a wide image's caption band, which also holds the wordmark, so the
    /// place can reach the top.
    static let wideCaptionHeight = 104.0

    static func isWide(_ size: CGSize) -> Bool { size.width > size.height }

    /// The same band in an image of `size`: the wordmark and caption keep their heights in
    /// points, so a taller image gives the place the extra height.
    static func contentBand(for size: CGSize) -> (top: Double, bottom: Double) {
        let height = Double(size.height), portrait = Double(self.size.height)
        if isWide(size) { return (0, 1 - wideCaptionHeight / height) }
        return (contentTop * portrait / height, 1 - (1 - contentBottom) * portrait / height)
    }

    /// Width over height of the content band of an image of `size`.
    static func contentAspect(for size: CGSize) -> Double {
        let band = contentBand(for: size)
        return Double(size.width) / (Double(size.height) * (band.bottom - band.top))
    }

    /// The share of an image of `size` that ground of this shape, width over height, covers
    /// when fitted into the image's content band.
    static func coverage(groundAspect: Double, size: CGSize) -> Double {
        let band = contentBand(for: size)
        let content = contentAspect(for: size)
        return (band.bottom - band.top) * min(groundAspect / content, content / groundAspect)
    }

    /// The shape the ground covers most of: 9:16 for New Jersey, 2:3 for France, 4:5 for New
    /// York and 16:9 for Pennsylvania. A long walk in a city takes a shape the same way.
    static func size(forGroundAspect aspect: Double) -> CGSize {
        sizes.max { coverage(groundAspect: aspect, size: $0) < coverage(groundAspect: aspect, size: $1) } ?? size
    }

    /// Smallest ground width a share image shows, so a state card reads as a state even
    /// when one town in it was visited. Used for a state or country only when its border
    /// is not found; a found border sets the frame instead. A city's is about the 24 cells
    /// a place card's thumbnail shows at least (`AtlasFootprint.minimumCellsAcross`), so a
    /// short walk fills the image as it fills the card.
    static func minimumMeters(for level: AtlasLevel) -> Double {
        switch level {
        case .cities:    1_000
        case .states:    300_000
        case .countries: 1_500_000
        }
    }

    /// How much wider than the ground to frame the image is: room around a walk, and a thin
    /// margin around a border, so a country's border nearly meets the image's edges.
    static let walkPadding = 1.24
    static let borderPadding = 1.06

    /// The map rectangle to photograph for a place with these cells (`frame(for:level:border:)`).
    static func mapRect(for cells: [CellID], level: AtlasLevel, border: AtlasBorder? = nil) -> MKMapRect {
        frame(for: cells, level: level, border: border).rect
    }

    /// The map rectangle to photograph for a place with these cells, and the size of the image
    /// to draw it at (`size(forGroundAspect:)`). With the place's border, it holds the part of the border
    /// walked in (`AtlasBorder.frame(around:)`), so a state shows all of itself, however
    /// little was walked. A border too small to frame by, such as Monaco's, is framed like a
    /// city, so the ground walked fills the image.
    static func frame(for cells: [CellID], level: AtlasLevel,
                      border: AtlasBorder? = nil) -> (rect: MKMapRect, size: CGSize) {
        var box = AtlasGeometry.boundingMapRect(of: AtlasGeometry.mapPoints(for: cells))
        guard !box.isNull else { return (.world, size) }
        let framedByBorder = border?.frames == true
        if let border, framedByBorder { box = border.frame(around: box) }
        let latitude = MKMapPoint(x: 0, y: box.midY).coordinate.latitude
        let minimum = minimumMeters(for: border == nil ? level : .cities) * MKMapPointsPerMeterAtLatitude(latitude)
        let padding = framedByBorder ? borderPadding : walkPadding
        let ground = MKMapSize(width: max(box.width, minimum) * padding, height: max(box.height, minimum) * padding)
        let size = Self.size(forGroundAspect: ground.width / ground.height)
        let band = contentBand(for: size)
        let aspect = Double(size.height / size.width)
        let world = MKMapSize.world
        let width = min(max(ground.width, ground.height * contentAspect(for: size)), world.width, world.height / aspect)
        let height = width * aspect
        let y = box.midY - height * (band.top + band.bottom) / 2
        return (MKMapRect(x: box.midX - width / 2, y: min(max(y, 0), world.height - height),
                          width: width, height: height), size)
    }

    // MARK: Image

    /// Photographs the map and draws the card over it. Needs the network for map tiles.
    /// The drawing runs on the main actor: about a tenth of a second for a few thousand
    /// cells, longer for a very large place.
    static func image(for place: AtlasPlace, cells: [CellID],
                      style: AtlasShareStyle = .dusk) async throws -> UIImage {
        let border = AtlasBorders.border(around: cells, level: place.level)
        let (rect, size) = frame(for: cells, level: place.level, border: border)
        let snapshot = try await snapshot(of: rect, size: size, map: style.foggedMap)
        let other = style.clearedMap == style.foggedMap
            ? nil : try await self.snapshot(of: rect, size: size, map: style.clearedMap).image
        // The clearings need a picture of their own only when it differs from the one under the fog.
        let differs = other != nil || style.foggedSaturation != style.clearedSaturation
        let cleared = differs ? adjusted(other ?? snapshot.image, saturation: style.clearedSaturation) : nil

        var cellSize: CGFloat = 0
        if let first = cells.first {
            let bounds = GridMath.bounds(for: first)
            let a = snapshot.point(for: bounds.min), b = snapshot.point(for: bounds.max)
            cellSize = max(abs(b.x - a.x), abs(b.y - a.y))
        }
        return render(map: adjusted(snapshot.image, saturation: style.foggedSaturation), clearedMap: cleared,
                      cellPoints: cells.map { snapshot.point(for: GridMath.center(for: $0)) },
                      cellSize: cellSize, caption: caption(for: place), style: style, size: size)
    }

    private static func snapshot(of rect: MKMapRect, size: CGSize,
                                 map: AtlasShareStyle.Map) async throws -> MKMapSnapshotter.Snapshot {
        let options = MKMapSnapshotter.Options()
        options.mapRect = rect
        options.size = size
        options.traitCollection = UITraitCollection { traits in
            traits.userInterfaceStyle = map == .dark ? .dark : .light
            traits.displayScale = scale
        }
        options.preferredConfiguration = mapConfiguration(for: map)
        return try await MKMapSnapshotter(options: options).start()
    }

    static func mapConfiguration(for map: AtlasShareStyle.Map) -> MKMapConfiguration {
        switch map {
        case .light, .dark:
            let configuration = MKStandardMapConfiguration()
            configuration.pointOfInterestFilter = .excludingAll
            return configuration
        case .hybrid:
            let configuration = MKHybridMapConfiguration()
            configuration.pointOfInterestFilter = .excludingAll
            return configuration
        case .imagery:
            return MKImageryMapConfiguration()
        }
    }

    private static let filterContext = CIContext()

    /// `image` with its colour strengthened or drained; unchanged at 1.
    static func adjusted(_ image: UIImage, saturation: CGFloat) -> UIImage {
        guard saturation != 1, let input = CIImage(image: image) else { return image }
        let output = input.applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: saturation])
        guard let result = filterContext.createCGImage(output, from: input.extent) else { return image }
        return UIImage(cgImage: result, scale: image.scale, orientation: image.imageOrientation)
    }

    /// Draws the fog, clearings and caption over `map`.
    ///
    /// - Parameters:
    ///   - clearedMap: a different picture of the same ground to show in the clearings.
    ///   - cellPoints: centres of the place's cells in the image's points.
    ///   - cellSize: side of one cell in the image's points.
    ///   - size: one of `sizes`, matching the map.
    static func render(map: UIImage?, clearedMap: UIImage? = nil, cellPoints: [CGPoint], cellSize: CGFloat,
                       caption: AtlasShareCaption, style: AtlasShareStyle = .dusk,
                       size: CGSize = size) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        format.opaque = true
        let bounds = CGRect(origin: .zero, size: size)
        // The clearings as a picture of their own, for the looks that swap the map in them.
        let clearings = clearedMap.map { _ in
            clearingsImage(over: cellPoints, cellSize: cellSize, in: bounds, spread: 1)
        }
        return UIGraphicsImageRenderer(size: size, format: format).image { renderer in
            let context = renderer.cgContext
            if let map {
                map.draw(in: bounds)
            } else {
                context.setFillColor(UIColor(red: 0.667, green: 0.827, blue: 0.875, alpha: 1).cgColor)
                context.fill(bounds)
            }
            if let clearedMap, let clearings {
                context.beginTransparencyLayer(auxiliaryInfo: nil)
                clearedMap.draw(in: bounds)
                clearings.draw(in: bounds, blendMode: .destinationIn, alpha: 1)
                context.endTransparencyLayer()
            }
            drawFog(over: cellPoints, cellSize: cellSize, in: bounds, context: context, style: style)
            draw(caption, in: bounds, context: context)
        }
    }

    // MARK: Fog

    static let fogColor = AtlasShareStyle.dusk.fogColor
    private static let cloudColor: (red: Double, green: Double, blue: Double) = (120, 135, 175)

    /// Below this cell size the image is a region seen from far away: clearings get a larger
    /// floor and a halo, so each visited town glows through the fog.
    static let regionalCellSize: CGFloat = 0.5
    static let minimumRadius: CGFloat = 3.5
    static let regionalMinimumRadius: CGFloat = 6.25
    static let haloRadius: CGFloat = 23

    /// The radius of the clearing around one cell: fully clear over its inner half.
    static func clearingRadius(cellSize: CGFloat) -> CGFloat {
        max(cellSize * 0.9, cellSize < regionalCellSize ? regionalMinimumRadius : minimumRadius) * 1.6
    }

    private struct Bucket: Hashable {
        let x: Int
        let y: Int
    }

    /// One point per `spacing` square: cells that land on the same spot are drawn once.
    private static func distinct(_ points: [CGPoint], spacing: CGFloat, within rect: CGRect) -> [CGPoint] {
        var seen = Set<Bucket>()
        return points.filter {
            rect.contains($0)
                && seen.insert(Bucket(x: Int(($0.x / spacing).rounded()), y: Int(($0.y / spacing).rounded()))).inserted
        }
    }

    static func drawFog(over points: [CGPoint], cellSize: CGFloat, in bounds: CGRect,
                        context: CGContext, style: AtlasShareStyle = .dusk) {
        // Made before the layer opens: it is drawn with its own renderer.
        let rim = style.rimColor.map { color in
            (color, clearingsImage(over: points, cellSize: cellSize, in: bounds, spread: rimSpread))
        }
        context.saveGState()
        defer { context.restoreGState() }
        // The clearings erase the fog only, not the map under it.
        context.beginTransparencyLayer(auxiliaryInfo: nil)
        defer { context.endTransparencyLayer() }

        context.setFillColor(style.fogColor.cgColor)
        context.fill(bounds)
        drawClouds(in: bounds, context: context)
        if let (color, image) = rim {
            fill(color, through: image, in: bounds, context: context)
        }

        context.setBlendMode(.destinationOut)
        drawClearings(over: points, cellSize: cellSize, in: bounds, context: context, spread: 1)
        context.setBlendMode(.normal)
    }

    /// How much wider than a clearing its rim of light reaches.
    static let rimSpread: CGFloat = 3.2

    /// Draws every clearing in black with the context's blend mode: solid over its inner
    /// half and fading out, or fading all the way from the centre when `spread` widens it.
    private static func drawClearings(over points: [CGPoint], cellSize: CGFloat, in bounds: CGRect,
                                      context: CGContext, spread: CGFloat) {
        let space = CGColorSpaceCreateDeviceRGB()
        func gradient(alpha: CGFloat, solidTo: CGFloat) -> CGGradient? {
            let colors = [UIColor.black.withAlphaComponent(alpha).cgColor,
                          UIColor.black.withAlphaComponent(alpha).cgColor, UIColor.clear.cgColor]
            return CGGradient(colorsSpace: space, colors: colors as CFArray, locations: [0, solidTo, 1])
        }
        func draw(_ centres: [CGPoint], radius: CGFloat, gradient: CGGradient?) {
            guard let gradient else { return }
            for centre in centres {
                context.drawRadialGradient(gradient, startCenter: centre, startRadius: 0,
                                           endCenter: centre, endRadius: radius, options: [])
            }
        }

        if cellSize < regionalCellSize {
            draw(distinct(points, spacing: 3, within: bounds.insetBy(dx: -haloRadius, dy: -haloRadius)),
                 radius: haloRadius, gradient: gradient(alpha: 0.3, solidTo: 0))
        }
        let radius = clearingRadius(cellSize: cellSize) * spread
        // A widened clearing is drawn from fewer, fainter points, so it stays a soft glow
        // where many overlap.
        draw(distinct(points, spacing: spread == 1 ? 0.5 : 4, within: bounds.insetBy(dx: -radius, dy: -radius)),
             radius: radius, gradient: gradient(alpha: spread == 1 ? 1 : 0.3, solidTo: spread == 1 ? 0.5 : 0))
    }

    /// The clearings alone, on nothing.
    private static func clearingsImage(over points: [CGPoint], cellSize: CGFloat, in bounds: CGRect,
                                       spread: CGFloat) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: bounds.size, format: format).image { renderer in
            drawClearings(over: points, cellSize: cellSize, in: bounds, context: renderer.cgContext, spread: spread)
        }
    }

    /// Fills `bounds` with `color` wherever `mask` is opaque, with the context's blend mode.
    private static func fill(_ color: UIColor, through mask: UIImage, in bounds: CGRect, context: CGContext) {
        context.beginTransparencyLayer(auxiliaryInfo: nil)
        context.setFillColor(color.cgColor)
        context.fill(bounds)
        mask.draw(in: bounds, blendMode: .destinationIn, alpha: 1)
        context.endTransparencyLayer()
    }

    private static func drawClouds(in bounds: CGRect, context: CGContext) {
        guard let clouds else { return }
        context.saveGState()
        context.interpolationQuality = .high
        // Kept 4:5 and scaled to cover the bounds, so a tall image or a thumbnail crops the
        // clouds rather than stretching them.
        let width = max(bounds.width, bounds.height * size.width / size.height)
        let height = width * size.height / size.width
        context.draw(clouds, in: CGRect(x: bounds.midX - width / 2, y: bounds.midY - height / 2,
                                        width: width, height: height))
        context.restoreGState()
    }

    /// Soft lighter patches for the fog: three octaves of smooth value noise, the same on
    /// every image. Computed at a tenth of the image's pixels and stretched; stretching a
    /// lattice of a few random pixels instead leaves a faint grid.
    private static let clouds: CGImage? = {
        let width = 108, height = 135
        var seed: UInt64 = 0xD05C
        func random() -> Double {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Double(seed >> 11) / Double(1 << 53)
        }
        var clear = [Double](repeating: 1, count: width * height)
        for (columns, strength) in [(5, 0.20), (11, 0.14), (23, 0.10)] {
            let rows = Int((Double(columns) * 1.25).rounded())
            let stride = columns + 1
            let lattice = (0..<(stride * (rows + 1))).map { _ in random() }
            for y in 0..<height {
                let fy = Double(y) / Double(height) * Double(rows)
                let y0 = min(Int(fy), rows - 1)
                let ty = fy - Double(y0), sy = ty * ty * (3 - 2 * ty)
                for x in 0..<width {
                    let fx = Double(x) / Double(width) * Double(columns)
                    let x0 = min(Int(fx), columns - 1)
                    let tx = fx - Double(x0), sx = tx * tx * (3 - 2 * tx)
                    let top    = lattice[y0 * stride + x0] * (1 - sx) + lattice[y0 * stride + x0 + 1] * sx
                    let bottom = lattice[(y0 + 1) * stride + x0] * (1 - sx) + lattice[(y0 + 1) * stride + x0 + 1] * sx
                    clear[y * width + x] *= 1 - strength * (top * (1 - sy) + bottom * sy)
                }
            }
        }
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        for index in 0..<(width * height) {
            let coverage = 1 - clear[index]   // premultiplied
            pixels[index * 4]     = UInt8(cloudColor.red * coverage)
            pixels[index * 4 + 1] = UInt8(cloudColor.green * coverage)
            pixels[index * 4 + 2] = UInt8(cloudColor.blue * coverage)
            pixels[index * 4 + 3] = UInt8(coverage * 255)
        }
        return pixels.withUnsafeMutableBytes { buffer in
            CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                      bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.makeImage()
        }
    }()

    // MARK: Caption

    /// The caption along the bottom: stacked under a wordmark at the top in a portrait image,
    /// and in a wide image a shorter band with the name on the left and the numbers and the
    /// wordmark on the right.
    private static func draw(_ caption: AtlasShareCaption, in bounds: CGRect, context: CGContext) {
        let wide = isWide(bounds.size)
        // A scrim under the text, fading up into the fog.
        let scrimHeight: CGFloat = wide ? 150 : 210
        let scrim = { (alpha: CGFloat) in UIColor(red: 8 / 255, green: 10 / 255, blue: 18 / 255, alpha: alpha).cgColor }
        if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                                     colors: [scrim(0), scrim(0.72), scrim(0.92)] as CFArray,
                                     locations: [0, 0.55, 1]) {
            context.drawLinearGradient(gradient, start: CGPoint(x: 0, y: bounds.maxY - scrimHeight),
                                       end: CGPoint(x: 0, y: bounds.maxY), options: [])
        }

        let left: CGFloat = 32
        let width = bounds.width - 2 * left
        func text(_ string: String, font: UIFont, alpha: CGFloat = 1, kern: CGFloat = 0) -> NSAttributedString {
            NSAttributedString(string: string, attributes: [
                .font: font, .kern: kern, .foregroundColor: UIColor.white.withAlphaComponent(alpha),
            ])
        }
        func draw(_ string: NSAttributedString, font: UIFont, baseline: CGFloat, trailing: Bool = false) {
            let x = trailing ? bounds.maxX - left - string.size().width : left
            string.draw(at: CGPoint(x: x, y: baseline - font.ascender))
        }
        /// Cut short with an ellipsis where it would not fit `maxWidth`.
        func draw(_ string: NSAttributedString, font: UIFont, baseline: CGFloat, maxWidth: CGFloat) {
            let truncated = NSMutableAttributedString(attributedString: string)
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineBreakMode = .byTruncatingTail
            truncated.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: truncated.length))
            truncated.draw(with: CGRect(x: left, y: baseline - font.ascender, width: max(0, maxWidth), height: font.lineHeight),
                           options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], context: nil)
        }

        let kickerFont = UIFont.systemFont(ofSize: 13, weight: .bold)
        let kicker = text(caption.kicker, font: kickerFont, alpha: 0.75, kern: 2.5)
        let statsFont = UIFont.systemFont(ofSize: 20, weight: .semibold)
        let stats = text(caption.stats, font: statsFont)
        let detailFont = UIFont.systemFont(ofSize: 15, weight: .medium)
        let detail = text(caption.detail, font: detailFont, alpha: 0.75)
        let markFont = UIFont.systemFont(ofSize: 12, weight: .bold)
        let mark = text("FOG OF WALK", font: markFont, alpha: 0.9)
        // The numbers sit beside the name in a wide image, which leaves it the rest of the width.
        let titleWidth = wide ? width - max(stats.size().width, detail.size().width) - 24 : width

        draw(kicker, font: kickerFont, baseline: bounds.maxY - (wide ? 80 : 134))

        // A long name shrinks to fit the width, and past that is cut short.
        var titleFont = UIFont.systemFont(ofSize: 48, weight: .heavy)
        while titleFont.pointSize > 22, text(caption.title, font: titleFont).size().width > titleWidth {
            titleFont = UIFont.systemFont(ofSize: titleFont.pointSize - 2, weight: .heavy)
        }
        draw(text(caption.title, font: titleFont), font: titleFont, baseline: bounds.maxY - (wide ? 32 : 86),
             maxWidth: titleWidth)

        draw(stats, font: statsFont, baseline: bounds.maxY - 55, trailing: wide)
        draw(detail, font: detailFont, baseline: bounds.maxY - 31, trailing: wide)
        draw(mark, font: markFont, baseline: wide ? bounds.maxY - 80 : 38, trailing: true)
    }

    // MARK: File

    /// Writes the image where the share sheet can read it, named after the place.
    ///
    /// - Parameter placeID: tells apart places that share a name, such as two cities called
    ///   Portland, whose images can be open at once.
    static func write(_ image: UIImage, named name: String, placeID: String = "",
                      style: AtlasShareStyle = .dusk) -> URL? {
        guard let data = image.jpegData(compressionQuality: 0.9) else { return nil }
        // A folder per look and place, so one image's file is not replaced by another's while
        // it is being shared.
        let placeFolder = placeID.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AtlasShare", isDirectory: true)
            .appendingPathComponent(style.rawValue, isDirectory: true)
            .appendingPathComponent(placeFolder, isDirectory: true)
        let safeName = name.components(separatedBy: CharacterSet(charactersIn: "/:\\")).joined(separator: " ")
        let url = directory.appendingPathComponent("\(safeName) - Fog of Walk.jpg")
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
            return url
        } catch {
            return nil
        }
    }
}
