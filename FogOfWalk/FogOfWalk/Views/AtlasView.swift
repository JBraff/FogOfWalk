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
                Picker("Period", selection: Bindable(model).range) {
                    ForEach(AtlasRange.allCases) { range in
                        Text(range.title).tag(range)
                    }
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("atlasRange")

                summaryCards
                Text(Self.summaryCaption(range: model.range, total: model.total, sort: model.effectiveSort))
                    .font(.footnote)
                    .foregroundStyle(.secondary)

                levelTabs
                if model.range != .allTime { legend }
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
            if model.range == .allTime {
                SummaryCard(label: "EXPLORED", count: model.total.visited,
                            unit: "\(Self.areaNoun(model.total.visited)) · "
                                + AtlasFormat.squareKilometers(model.total.visitedSquareKilometers),
                            isSelected: false, action: nil)
            } else {
                SummaryCard(label: "DISCOVERED", count: model.total.discovered,
                            unit: "new \(Self.areaNoun(model.total.discovered))",
                            isSelected: model.sort == .discovered) { model.sort = .discovered }
                SummaryCard(label: "VISITED", count: model.total.visited,
                            unit: "\(Self.areaNoun(model.total.visited)) visited",
                            isSelected: model.sort == .visited) { model.sort = .visited }
            }
        }
    }

    static func areaNoun(_ count: Int) -> String {
        count == 1 ? "area" : "areas"
    }

    /// The line under the summary cards.
    static func summaryCaption(range: AtlasRange, total: AtlasCounts, sort: AtlasSort) -> String {
        guard range != .allTime else { return "Everything you have ever uncovered" }
        return "\(range.periodTitle) · \(AtlasFormat.squareKilometers(total.visitedSquareKilometers)) visited, "
            + "\(AtlasFormat.squareKilometers(total.discoveredSquareKilometers)) of it new · "
            + "sorted by \(sort == .discovered ? "new" : "visited")"
    }

    // MARK: - Levels

    private var levelTabs: some View {
        HStack(spacing: 20) {
            ForEach(AtlasLevel.allCases) { level in
                Button {
                    model.level = level
                } label: {
                    Text("\(level.title) · \(model.rowsByLevel[level]?.count ?? 0)")
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(model.level == level ? Color.primary : Color.secondary)
                        .padding(.vertical, 6)
                        .overlay(alignment: .bottom) {
                            Rectangle()
                                .fill(model.level == level ? Color(AtlasPalette.dynamicColor(for: .new)) : .clear)
                                .frame(height: 3)
                        }
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(model.level == level ? .isSelected : [])
            }
            Spacer()
        }
    }

    private var legend: some View {
        HStack(spacing: 14) {
            ForEach([(AtlasCellKind.new, "New"), (.visitedAgain, "Visited again"), (.before, "Explored before")],
                    id: \.1) { kind, title in
                HStack(spacing: 5) {
                    RoundedRectangle(cornerRadius: 3)
                        .fill(Color(AtlasPalette.dynamicColor(for: kind)))
                        .stroke(Color.secondary.opacity(0.4), lineWidth: kind == .before ? 1 : 0)
                        .frame(width: 9, height: 9)
                    Text(title)
                }
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }

    // MARK: - Places

    @ViewBuilder
    private var placeCards: some View {
        if model.rows.isEmpty {
            Text(Self.emptyText(range: model.range))
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .padding(.vertical, 16)
        } else {
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible())], spacing: 10) {
                ForEach(model.rows) { row in
                    NavigationLink {
                        AtlasShareView(atlas: model.atlas, place: row.place, onNavigate: onNavigate)
                    } label: {
                        PlaceCard(row: row, model: model)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    static func emptyText(range: AtlasRange) -> String {
        switch range {
        case .today:   "Nowhere visited today."
        case .allTime: "Nowhere visited yet."
        default:       "Nowhere visited in this period."
        }
    }
}

// MARK: - SummaryCard

private struct SummaryCard: View {
    let label: String
    let count: Int
    let unit: String
    let isSelected: Bool
    /// Nil when there is nothing to choose, as for all time.
    let action: (() -> Void)?

    var body: some View {
        Button { action?() } label: {
            VStack(alignment: .leading, spacing: 1) {
                Text(label)
                    .font(.caption2.weight(.bold))
                    .kerning(1.2)
                Text(count.formatted())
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
        .disabled(action == nil)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

// MARK: - PlaceCard

private struct PlaceCard: View {
    @Environment(\.colorScheme) private var colorScheme

    let row: AtlasRow
    let model: AtlasModel

    @State private var footprint: UIImage?

    /// Everything a footprint is drawn from. The counts change when a reload adds cells.
    private struct FootprintKey: Equatable {
        let place: String
        let areas: Int
        let counts: AtlasCounts
        let cutoff: Date?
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

            Text(row.place.name)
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
        // Drawn when the card scrolls into view, and again when the period or appearance changes.
        // The map behind it is fetched once per place and kept.
        .task(id: FootprintKey(place: row.id, areas: row.place.areaCount, counts: row.counts,
                               cutoff: model.cutoff, isDark: colorScheme == .dark)) {
            let cells = model.atlas.footprint(of: row.place, since: model.cutoff)
            let isDark = colorScheme == .dark
            let mapRect = AtlasFootprint.layout(of: cells.map(\.id))?.mapRect
            // The plain footprint shows until the map arrives, and stays if it cannot.
            let cached = mapRect.flatMap { AtlasFootprint.cachedMap(of: $0) }
            footprint = AtlasFootprint.image(cells: cells, isDark: isDark, map: cached)
            guard cached == nil, let mapRect, let map = await AtlasFootprint.map(of: mapRect),
                  !Task.isCancelled else { return }
            footprint = AtlasFootprint.image(cells: cells, isDark: isDark, map: map)
        }
    }

    private var counts: Text {
        let visited = Text(row.counts.visited.formatted()).fontWeight(.semibold)
        guard model.range != .allTime else { return Text("\(visited) \(AtlasView.areaNoun(row.counts.visited))") }
        let discovered = Text(row.counts.discovered.formatted())
            .fontWeight(.semibold)
            .foregroundStyle(Color(AtlasPalette.dynamicColor(for: .new)))
        return Text("\(visited) visited · \(discovered) new")
    }
}
