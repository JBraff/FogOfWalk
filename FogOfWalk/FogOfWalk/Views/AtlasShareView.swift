import SwiftUI

/// A place's share image filling the screen on black, opened straight from its Atlas card.
/// Swiping sideways moves to the next or previous place in the Atlas's order. The image
/// pinches to zoom, and a tap on it when not zoomed closes the screen. A small bar along the
/// bottom switches the look, for every place, and offers Share and Show on Map for the place
/// on screen. Turned to landscape, the screen is for looking: the bar and the close button are
/// hidden so a wide image fills it, and a tap still closes it.
struct AtlasShareView: View {
    let atlas: Atlas
    /// The places to swipe through.
    let places: [AtlasPlace]
    /// Closes this screen and shows the place on the map; nil where there is no map.
    var onShowOnMap: ((MapNavigationTarget) -> Void)?

    init(atlas: Atlas, places: [AtlasPlace], startingAt place: AtlasPlace,
         onShowOnMap: ((MapNavigationTarget) -> Void)?) {
        self.atlas = atlas
        self.places = places
        self.onShowOnMap = onShowOnMap
        _currentID = State(initialValue: place.id)
    }

    private enum Phase {
        case loading
        /// The URL is nil when the image could not be written for the share sheet.
        case ready(UIImage, URL?)
        case failed
    }

    private struct ImageKey: Hashable {
        let place: String
        let style: AtlasShareStyle
    }

    @Environment(\.dismiss) private var dismiss
    /// Wider than tall, matching where `ZoomableImageView` fits the image to the full height.
    @State private var isLandscape = false
    @State private var style = AtlasShareStyle.allCases[0]
    @State private var currentID: String
    /// What has been made so far, by place and look.
    @State private var phases: [ImageKey: Phase] = [:]

    private var place: AtlasPlace { places.first { $0.id == currentID } ?? places[0] }
    private var phase: Phase { phase(of: place) }

    private func phase(of place: AtlasPlace) -> Phase {
        phases[ImageKey(place: place.id, style: style)] ?? .loading
    }

    private var saveFailed: Bool {
        if case .ready(_, nil) = phase { true } else { false }
    }

    /// What the loading task depends on: it starts again after a swipe or a change of look.
    private struct LoadKey: Equatable {
        let place: String
        let style: AtlasShareStyle
    }

    var body: some View {
        GeometryReader { proxy in
            let margin = Self.fitMargin(safeArea: proxy.safeAreaInsets)
            let landscape = proxy.size.width > proxy.size.height
            ZStack {
                Color.black.ignoresSafeArea()
                TabView(selection: $currentID) {
                    ForEach(places) { place in
                        page(for: place, fitMargin: margin)
                            .tag(place.id)
                    }
                }
                .tabViewStyle(.page(indexDisplayMode: .never))
                .ignoresSafeArea()
            }
            .onChange(of: landscape, initial: true) { isLandscape = landscape }
        }
        .overlay(alignment: .topTrailing) {
            if !isLandscape { closeButton }
        }
        .overlay(alignment: .bottom) {
            if !isLandscape { controls }
        }
        .environment(\.colorScheme, .dark)
        .statusBarHidden()
        .task(id: LoadKey(place: currentID, style: style)) { await loadAround() }
    }

    /// One place's image, loaded by `loadAround`. Its views stay the same while the image is
    /// made, with the spinner and the retry only hidden: swapping a page's views made the pager
    /// redraw the page on screen with a fade, and while it settled after a swipe, stop part way
    /// between two places.
    private func page(for place: AtlasPlace, fitMargin: CGFloat) -> some View {
        let phase = phase(of: place)
        let image: UIImage? = if case .ready(let image, _) = phase { image } else { nil }
        let loading = if case .loading = phase { true } else { false }
        let failed = if case .failed = phase { true } else { false }
        return ZStack {
            ZoomableImageView(image: image, accessibilityLabel: "Share image for \(place.name)",
                              fitMargin: fitMargin) { dismiss() }
            ProgressView()
                .tint(.white)
                .accessibilityLabel("Loading the image for \(place.name)")
                .opacity(loading ? 1 : 0)
                .accessibilityHidden(!loading)
            VStack(spacing: 12) {
                Text("Couldn\u{2019}t load the map. Check your connection and try again.")
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.white)
                Button("Try Again") {
                    Task { await load(place) }
                }
                .buttonStyle(.bordered)
                .tint(.white)
            }
            .padding(24)
            .opacity(failed ? 1 : 0)
            .allowsHitTesting(failed)
            .accessibilityHidden(!failed)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// Room above and below a fitted image for the close button (44 points and its 16-point
    /// padding either side) and the bar (32-point icons with 8 and 12 points of padding either
    /// side) inside the safe areas, so a 9:16 image is not under them.
    static func fitMargin(safeArea: EdgeInsets) -> CGFloat {
        max(safeArea.top + 76, safeArea.bottom + 72)
    }

    private var closeButton: some View {
        Button {
            dismiss()
        } label: {
            Image(systemName: "xmark")
                .font(.body.weight(.semibold))
                .foregroundStyle(.white)
                .padding(12)
                .background(.ultraThinMaterial, in: Circle())
        }
        .accessibilityLabel("Close")
        .accessibilityIdentifier("atlasFullScreenClose")
        .padding(16)
    }

    /// Taps around the bar are absorbed, so a near miss does not close the screen. The bar keeps
    /// its width while a look loads, so the picker does not move under the finger.
    private var controls: some View {
        HStack(spacing: 12) {
            Picker("Look", selection: $style) {
                ForEach(AtlasShareStyle.allCases) { style in
                    Text(style.title).tag(style)
                }
            }
            .pickerStyle(.segmented)
            .fixedSize()
            .accessibilityIdentifier("atlasShareStyle")

            if case .ready(let image, let url?) = phase {
                ShareLink(item: url, preview: SharePreview(place.name, image: Image(uiImage: image))) {
                    controlIcon("square.and.arrow.up")
                }
                .accessibilityLabel("Share")
                .accessibilityIdentifier("atlasShare")
            } else {
                // Dimmed while the image loads, and if it could not be saved for sharing.
                Button {} label: { controlIcon("square.and.arrow.up").opacity(0.4) }
                    .disabled(true)
                    .accessibilityLabel("Share")
                    .accessibilityHint(saveFailed ? "Couldn\u{2019}t save the image for sharing." : "")
            }

            if let onShowOnMap {
                Button {
                    let geometry = localityGeometry(atlas.cellIDs(of: place))
                    onShowOnMap(MapNavigationTarget(center: geometry.center, span: geometry.span))
                } label: {
                    controlIcon("map")
                }
                .accessibilityLabel("Show on Map")
                .accessibilityIdentifier("atlasShowOnMap")
            }
        }
        .padding(8)
        .background(.ultraThinMaterial, in: Capsule())
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
        .onTapGesture {}
    }

    private func controlIcon(_ systemName: String) -> some View {
        Image(systemName: systemName)
            .font(.body.weight(.semibold))
            .foregroundStyle(.white)
            .frame(width: 36, height: 32)
    }

    /// Makes the image on screen, then those of the places either side, so a swipe usually
    /// finds its image ready. Images more than two places away are dropped to save
    /// memory and made again if swiped back to.
    private func loadAround() async {
        guard let index = places.firstIndex(where: { $0.id == currentID }) else { return }
        let near = Set(places[max(0, index - 2)...min(places.count - 1, index + 2)].map(\.id))
        phases = phases.filter { near.contains($0.key.place) }
        for neighbour in [index, index + 1, index - 1] where places.indices.contains(neighbour) {
            await load(places[neighbour])
            if Task.isCancelled { return }
        }
    }

    /// Makes one place's image in the current look, unless it is already made.
    private func load(_ place: AtlasPlace) async {
        let key = ImageKey(place: place.id, style: style)
        if case .ready = phases[key] { return }
        phases[key] = .loading
        do {
            let image = try await AtlasShareCard.image(for: place, cells: atlas.cellIDs(of: place), style: key.style)
            phases[key] = .ready(image, AtlasShareCard.write(image, named: place.name, placeID: place.id,
                                                             style: key.style))
        } catch {
            // A swipe or a change of look cancels the task; that is not a failed download.
            if !Task.isCancelled { phases[key] = .failed }
        }
    }
}
