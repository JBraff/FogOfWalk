import SwiftUI

/// Admin-mode prototype of the places part of the stats sheet: the cities, states and
/// countries explored, as footprint cards that open a share image.
struct AtlasView: View {
    @Environment(ExplorationStore.self) private var store

    var onNavigate: ((MapNavigationTarget) -> Void)?

    @State private var model = AtlasModel()
    /// The visited-cell count the atlas was last read at. Coming back from a share image
    /// re-runs the task, and rereading every cell is only worth it when something was added.
    @State private var loadedCellCount: Int?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                summaryCards
                Text(Self.summaryCaption(sort: model.sort))
                    .font(.footnote)
                    .foregroundStyle(.secondary)

                levelTabs
                placeCards
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .navigationTitle("Your Atlas")
        .navigationBarTitleDisplayMode(.large)
        .task {
            guard loadedCellCount != store.visitedCellsCache.count else { return }
            loadedCellCount = store.visitedCellsCache.count
            model.load(context: store.viewContext)
        }
    }

    // MARK: - Summary

    private var summaryCards: some View {
        HStack(spacing: 10) {
            SummaryCard(label: "DISCOVERED", value: model.total.areas.formatted(),
                        unit: "\(Self.areaNoun(model.total.areas)) · "
                            + AtlasFormat.squareKilometers(model.total.squareKilometers),
                        isSelected: model.sort == .discovered) { model.sort = .discovered }
            SummaryCard(label: "POPULAR", value: model.total.days.formatted(),
                        unit: "\(Self.dayNoun(model.total.days)) out walking",
                        isSelected: model.sort == .popular) { model.sort = .popular }
        }
    }

    static func areaNoun(_ count: Int) -> String {
        count == 1 ? "area" : "areas"
    }

    static func dayNoun(_ count: Int) -> String {
        count == 1 ? "day" : "days"
    }

    /// The line under the summary cards.
    static func summaryCaption(sort: AtlasSort) -> String {
        switch sort {
        case .discovered: "All time · sorted by most discovered"
        case .popular:    "All time · sorted by most popular: the days you were there"
        }
    }

    // MARK: - Levels

    private var levelTabs: some View {
        HStack(spacing: 20) {
            ForEach(AtlasLevel.allCases) { level in
                Button {
                    model.level = level
                } label: {
                    Text("\(level.title) · \(model.placesByLevel[level]?.count ?? 0)")
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(model.level == level ? Color.primary : Color.secondary)
                        .padding(.vertical, 6)
                        .overlay(alignment: .bottom) {
                            Rectangle()
                                .fill(model.level == level ? Color(AtlasPalette.accent) : .clear)
                                .frame(height: 3)
                        }
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(model.level == level ? .isSelected : [])
            }
            Spacer()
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
                    NavigationLink {
                        AtlasShareView(atlas: model.atlas, place: place, onNavigate: onNavigate)
                    } label: {
                        PlaceCard(place: place, model: model)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }
}

// MARK: - SummaryCard

private struct SummaryCard: View {
    let label: String
    let value: String
    let unit: String
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 1) {
                Text(label)
                    .font(.caption2.weight(.bold))
                    .kerning(1.2)
                Text(value)
                    .font(.system(size: 32, weight: .heavy, design: .rounded))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                Text(unit)
                    .font(.footnote)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .foregroundStyle(isSelected ? Color(.systemBackground) : Color.primary)
            .background(isSelected ? Color.primary : Color(.secondarySystemBackground),
                        in: RoundedRectangle(cornerRadius: 16))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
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

    /// Both counts, with the one the cards are sorted by in the accent colour.
    private var counts: Text {
        let areas = Text(place.areaCount.formatted()).fontWeight(.semibold)
            .foregroundStyle(model.sort == .discovered ? Color(AtlasPalette.accent) : Color.secondary)
        let days = Text(place.days.formatted()).fontWeight(.semibold)
            .foregroundStyle(model.sort == .popular ? Color(AtlasPalette.accent) : Color.secondary)
        return Text("\(areas) \(AtlasView.areaNoun(place.areaCount)) · \(days) \(AtlasView.dayNoun(place.days))")
    }
}
