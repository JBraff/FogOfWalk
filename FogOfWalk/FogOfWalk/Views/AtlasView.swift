import SwiftUI

/// The stats sheet's first screen: the cities, states and countries explored, as footprint
/// cards that open a place's share image full screen.
struct AtlasView: View {
    @Environment(ExplorationStore.self) private var store

    /// Owned by the stats sheet, so switching to another tab and back keeps it.
    let model: AtlasModel
    var onNavigate: ((MapNavigationTarget) -> Void)?

    /// A place opened full screen, with the places to swipe through and the atlas their cell
    /// positions refer to.
    private struct OpenPlace: Identifiable {
        let atlas: Atlas
        let places: [AtlasPlace]
        let place: AtlasPlace
        var id: String { place.id }
    }

    /// The place whose share image fills the screen.
    @State private var openPlace: OpenPlace?
    /// Where Show on Map goes once the full-screen image has closed.
    @State private var mapTarget: MapNavigationTarget?

    /// Show on Map closes the image first and goes to the map once it has gone, so the stats
    /// sheet is not dismissed from under it.
    private func showOnMap(_ target: MapNavigationTarget) {
        mapTarget = target
        openPlace = nil
    }

    private func showPendingTarget() {
        guard let target = mapTarget else { return }
        mapTarget = nil
        onNavigate?(target)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                sortPicker
                levelTabs
                placeCards
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .task {
            model.loadIfChanged(context: store.viewContext, cellCount: store.visitedCellsCache.count,
                                historyGeneration: store.historyGeneration)
        }
        .fullScreenCover(item: $openPlace, onDismiss: showPendingTarget) { open in
            AtlasShareView(atlas: open.atlas, places: open.places, startingAt: open.place,
                           onShowOnMap: onNavigate.map { _ in showOnMap })
        }
    }

    // MARK: - Sort

    private var sortPicker: some View {
        Picker("Sort by", selection: Bindable(model).sort) {
            Text("Most popular").tag(AtlasSort.popular)
            Text("Most discovered").tag(AtlasSort.discovered)
        }
        .pickerStyle(.segmented)
    }

    static func areaNoun(_ count: Int) -> String {
        count == 1 ? "area" : "areas"
    }

    // MARK: - Levels

    private var levelTabs: some View {
        AtlasLevelTabs(counts: model.placesByLevel.mapValues(\.count), selection: model.level) {
            model.level = $0
        }
    }

    // MARK: - Places

    @ViewBuilder
    private var placeCards: some View {
        if model.places.isEmpty {
            Text("Nowhere visited yet.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .padding(.vertical, 16)
        } else {
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible())], spacing: 10) {
                ForEach(model.places) { place in
                    Button {
                        openPlace = OpenPlace(atlas: model.atlas, places: model.places, place: place)
                    } label: {
                        PlaceCard(place: place, model: model)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }
}

// MARK: - AtlasLevelTabs

/// The Cities, States and Countries tabs with their place counts. Each label stays on one
/// line; when large text makes the row too wide it scrolls sideways instead of wrapping.
struct AtlasLevelTabs: View {
    let counts: [AtlasLevel: Int]
    let selection: AtlasLevel
    let onSelect: (AtlasLevel) -> Void

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 20) {
                tabs
                Spacer(minLength: 0)
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 20) {
                    tabs
                }
            }
        }
    }

    private var tabs: some View {
        ForEach(AtlasLevel.allCases) { level in
            Button {
                onSelect(level)
            } label: {
                Text("\(level.title) · \(counts[level] ?? 0)")
                    .font(.callout.weight(.semibold))
                    .lineLimit(1)
                    .fixedSize()
                    .foregroundStyle(selection == level ? Color.primary : Color.secondary)
                    .padding(.vertical, 6)
                    .overlay(alignment: .bottom) {
                        Rectangle()
                            .fill(selection == level ? Color(AtlasPalette.accent) : .clear)
                            .frame(height: 3)
                    }
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(selection == level ? .isSelected : [])
        }
    }
}

// MARK: - PlaceCard

private struct PlaceCard: View {
    @Environment(\.colorScheme) private var colorScheme

    let place: AtlasPlace
    let model: AtlasModel

    @State private var footprint: UIImage?

    /// Everything a footprint is drawn from. The area count changes when a reload adds cells.
    private struct FootprintKey: Equatable {
        let place: String
        let areas: Int
        let isDark: Bool
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Group {
                if let footprint {
                    Image(uiImage: footprint)
                        .resizable()
                } else {
                    Color(AtlasPalette.fog(isDark: colorScheme == .dark))
                }
            }
            .aspectRatio(AtlasFootprint.size.width / AtlasFootprint.size.height, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .accessibilityHidden(true)

            Text(place.name)
                .font(.headline)
                .lineLimit(1)
                .padding(.top, 8)
            counts
                .font(.footnote)
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .padding(.horizontal, 8)
        .padding(.top, 8)
        .padding(.bottom, 12)
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 16))
        // Drawn when the card scrolls into view, and again when the appearance changes.
        // The map behind it is fetched once per place and kept.
        .task(id: FootprintKey(place: place.id, areas: place.areaCount, isDark: colorScheme == .dark)) {
            let cells = model.atlas.cellIDs(of: place)
            let isDark = colorScheme == .dark
            let mapRect = AtlasFootprint.layout(of: cells)?.mapRect
            // The plain footprint shows until the map arrives, and stays if it cannot.
            let cached = mapRect.flatMap { AtlasFootprint.cachedMap(of: $0) }
            footprint = AtlasFootprint.image(cells: cells, isDark: isDark, map: cached)
            guard cached == nil, let mapRect, let map = await AtlasFootprint.map(of: mapRect),
                  !Task.isCancelled else { return }
            footprint = AtlasFootprint.image(cells: cells, isDark: isDark, map: map)
        }
    }

    private var counts: Text {
        let areas = Text(place.areaCount.formatted()).fontWeight(.semibold)
        return Text("\(areas) \(AtlasView.areaNoun(place.areaCount))")
    }
}
