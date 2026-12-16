import Charts
import CoreData
import MapKit
import SwiftUI

/// The tabs of the stats sheet, the only way into Settings.
enum StatsScreen: CaseIterable, Identifiable {
    /// The places explored (`AtlasView`). The sheet opens on it.
    case atlas
    /// The original stats: daily discoveries, places by count, all-time totals and landmarks.
    case stats
    /// `SettingsView`.
    case settings

    var id: Self { self }

    var title: String {
        switch self {
        case .atlas:    "Atlas"
        case .stats:    "Stats"
        case .settings: "Settings"
        }
    }

    var systemImage: String {
        switch self {
        case .atlas:    "map"
        case .stats:    "chart.bar.xaxis"
        case .settings: "gearshape"
        }
    }
}

/// `Settings` is `SettingsView` in the app; a UI-test fixture supplies its own.
struct DiscoveryStatsView<Settings: View>: View {
    @Environment(ExplorationStore.self)  private var store
    @Environment(LandmarkStore.self)     private var landmarkStore
    @Environment(\.dismiss)              private var dismiss

    var onNavigate: ((MapNavigationTarget) -> Void)?
    private let settings: () -> Settings

    init(onNavigate: ((MapNavigationTarget) -> Void)? = nil,
         @ViewBuilder settings: @escaping () -> Settings) {
        self.onNavigate = onNavigate
        self.settings = settings
    }

    /// Always the atlas when the sheet opens; the choice is not remembered.
    @State private var screen: StatsScreen = .atlas
    @State private var atlasModel = AtlasModel()
    /// Read each time the Stats tab is shown, not while the sheet opens on the atlas.
    @State private var model = DiscoveryStatsModel()
    @State private var localityPeriod: LocalityPeriod = .thisWeek

    var body: some View {
        TabView(selection: $screen) {
            ForEach(StatsScreen.allCases) { screen in
                Tab(screen.title, systemImage: screen.systemImage, value: screen) {
                    content(for: screen)
                }
            }
        }
        // Reread now, so the Atlas never shows the old places when its tab comes back.
        .onChange(of: store.historyGeneration) {
            atlasModel.loadIfChanged(context: store.viewContext, cellCount: store.visitedCellsCache.count,
                                     historyGeneration: store.historyGeneration)
        }
    }

    @ViewBuilder
    private func content(for screen: StatsScreen) -> some View {
        switch screen {
        // An import or Clear Flight Data can remove or change the place an open share image
        // shows, so the Atlas goes back to its list.
        case .atlas:    tabStack(.atlas) { AtlasView(model: atlasModel, onNavigate: onNavigate) }
                            .id(store.historyGeneration)
        case .stats:    tabStack(.stats) { statsTab }
        // Settings brings its own navigation stack and Done button.
        case .settings: settings()
        }
    }

    private func tabStack<Content: View>(_ screen: StatsScreen,
                                         @ViewBuilder content: () -> Content) -> some View {
        NavigationStack {
            content()
                .navigationTitle(screen.title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { dismiss() }
                    }
                }
        }
    }

    // MARK: - Stats

    private var statsTab: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: 24) {
                    summaryCards
                    weeklyChart
                    localitySection(scrollTo: proxy)
                    statesSection(scrollTo: proxy)
                    countriesSection(scrollTo: proxy)
                    allTimeSection
                    landmarksSection
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 20)
            }
        }
        .task {
            model.refresh(context: store.viewContext)
        }
    }

    // MARK: - Summary cards

    private var summaryCards: some View {
        HStack(spacing: 12) {
            StatCard(title: "Today", count: model.last24HourCount)
            StatCard(title: "This Week", count: model.last7DaysByDay.reduce(0) { $0 + $1.count })
        }
    }

    // MARK: - 7-day bar chart

    private var weeklyChart: some View {
        GroupBox {
            Chart(model.last7DaysByDay) { entry in
                BarMark(
                    x: .value("Day", entry.date, unit: .day),
                    y: .value("Areas", entry.count)
                )
                .foregroundStyle(Color.accentColor)
            }
            .accessibilityLabel("Bar chart showing areas explored each day for the past 7 days")
            .chartXAxis {
                AxisMarks(values: .stride(by: .day)) { value in
                    AxisGridLine()
                    AxisValueLabel(format: .dateTime.weekday(.abbreviated))
                }
            }
            .chartYAxis {
                AxisMarks(position: .leading)
            }
            .frame(height: 180)
        } label: {
            Text("Daily Discoveries — Past 7 Days")
                .font(.headline)
        }
    }

    // MARK: - By location

    /// Collapsing a long list leaves the scroll offset where the expanded list ended, so
    /// Show Less scrolls just far enough to bring that list's section back into view.
    private func scrollBack(_ proxy: ScrollViewProxy, to section: String) -> () -> Void {
        { withAnimation { proxy.scrollTo(section) } }
    }

    private func localitySection(scrollTo proxy: ScrollViewProxy) -> some View {
        let data = model.locality(for: localityPeriod)
        return GroupBox {
            if data.isEmpty {
                Text("No areas explored \(localityPeriod.emptyStateLabel).")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                LocalityRowList(data: data, onNavigate: onNavigate, dismiss: { dismiss() },
                                onCollapse: scrollBack(proxy, to: "byLocation"))
                    // A new period starts collapsed rather than inheriting the last expansion.
                    .id(localityPeriod)
            }
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                Text("By Location")
                    .font(.headline)
                Picker("Period", selection: $localityPeriod) {
                    ForEach(LocalityPeriod.allCases) { period in
                        Text(period.displayName).tag(period)
                    }
                }
                .pickerStyle(.segmented)
            }
        }
        .id("byLocation")
    }

    // MARK: - States

    private func statesSection(scrollTo proxy: ScrollViewProxy) -> some View {
        LocalityListSection(title: "States",
                             visitedSummary: "\(model.stateStats.count) of \(USState.count) states visited",
                             emptyText: "No states explored yet.",
                             data: model.stateStats, onNavigate: onNavigate, dismiss: { dismiss() },
                             onCollapse: scrollBack(proxy, to: "states"))
            .id("states")
    }

    // MARK: - Countries

    private func countriesSection(scrollTo proxy: ScrollViewProxy) -> some View {
        LocalityListSection(title: "Countries", emptyText: "No countries explored yet.",
                             data: model.countryStats, onNavigate: onNavigate, dismiss: { dismiss() },
                             onCollapse: scrollBack(proxy, to: "countries"))
            .id("countries")
    }

    // MARK: - All time

    private var allTimeSection: some View {
        GroupBox {
            VStack(spacing: 8) {
                LabeledContent("Total areas", value: "\(model.allTimeTotal)")
                if let first = model.firstWalkDate {
                    LabeledContent(
                        "First walk",
                        value: first.formatted(date: .abbreviated, time: .omitted)
                    )
                }
                if let best = model.bestDayDate, model.bestDayCount > 0 {
                    LabeledContent(
                        "Best day",
                        value: "\(model.bestDayCount) areas on \(best.formatted(date: .abbreviated, time: .omitted))"
                    )
                }
                if model.totalDaysActive > 0 {
                    LabeledContent("Days active", value: "\(model.totalDaysActive)")
                }
                if model.currentStreak > 0 {
                    LabeledContent("Current streak", value: "\(model.currentStreak) \(model.currentStreak == 1 ? "day" : "days")")
                }
                if model.longestStreak > 0 {
                    LabeledContent("Longest streak", value: "\(model.longestStreak) \(model.longestStreak == 1 ? "day" : "days")")
                }
                if model.estimatedDistanceMeters > 0 {
                    VStack(alignment: .leading, spacing: 2) {
                        LabeledContent(
                            "Est. distance",
                            value: String(format: "%.1f km", model.estimatedDistanceMeters / 1000)
                        )
                        Text("Based on grid cell coverage")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                }
            }
        } label: {
            Text("All Time")
                .font(.headline)
        }
    }

    // MARK: - Famous Locations

    private var landmarksSection: some View {
        let discovered = landmarkStore.allLandmarks.filter { $0.isDiscovered }
            .sorted { ($0.firstDiscovered ?? .distantPast) > ($1.firstDiscovered ?? .distantPast) }
        let total = landmarkStore.allLandmarks.count

        return GroupBox {
            if total == 0 {
                Text("Walk around to find famous nearby locations!")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    LabeledContent("Found", value: "\(discovered.count) of \(total)")
                    if !discovered.isEmpty {
                        Divider()
                        ForEach(discovered.prefix(5), id: \.identifier) { landmark in
                            Button {
                                let target = MapNavigationTarget(
                                    center: CLLocationCoordinate2D(latitude: landmark.latitude,
                                                                   longitude: landmark.longitude),
                                    span: MKCoordinateSpan(latitudeDelta: 0.005, longitudeDelta: 0.005)
                                )
                                onNavigate?(target)
                                dismiss()
                            } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: LandmarkAnnotationView.categoryIcon[landmark.category] ?? "mappin.fill")
                                        .foregroundStyle(.blue)
                                        .frame(width: 20)
                                    Text(landmark.name)
                                        .font(.subheadline)
                                        .foregroundStyle(.primary)
                                    Spacer()
                                    HStack(spacing: 4) {
                                        if let date = landmark.firstDiscovered {
                                            Text(date.formatted(date: .abbreviated, time: .omitted))
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                        }
                                        if onNavigate != nil {
                                            Image(systemName: "chevron.right")
                                                .font(.caption)
                                                .foregroundStyle(.tertiary)
                                        }
                                    }
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .disabled(onNavigate == nil)
                        }
                    }
                }
            }
        } label: {
            Label("Famous Locations", systemImage: "star.fill")
                .font(.headline)
        }
    }

}

extension DiscoveryStatsView where Settings == SettingsView {
    init(onNavigate: ((MapNavigationTarget) -> Void)? = nil) {
        self.init(onNavigate: onNavigate) { SettingsView() }
    }
}

// MARK: - StatCard

private struct StatCard: View {
    let title: String
    let count: Int

    var body: some View {
        VStack(spacing: 4) {
            Text("\(count)")
                .font(.system(size: 36, weight: .bold, design: .rounded))
            Text(count == 1 ? "area" : "areas")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(title)
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 16)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
    }
}

// MARK: - LocalityRow

struct LocalityRow: View {
    let stat: LocalityStats
    let maxCount: Int
    var action: (() -> Void)? = nil

    var body: some View {
        if let action {
            Button(action: action) { row }
                .buttonStyle(.plain)
        } else {
            row
        }
    }

    private var row: some View {
        HStack(spacing: 12) {
            Text(stat.name)
                .font(.subheadline)
                .lineLimit(1)

            Spacer()

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.secondary.opacity(0.15))
                    Capsule()
                        .fill(Color.accentColor)
                        .frame(width: Self.fillWidth(count: stat.count, maxCount: maxCount,
                                                     trackWidth: geo.size.width, minimum: geo.size.height))
                }
            }
            .frame(width: 80, height: 8)

            // Size the column to the list's largest count so every row's bar lines up.
            Text(maxCount.formatted())
                .hidden()
                .overlay(alignment: .trailing) {
                    Text(stat.count.formatted())
                        .foregroundStyle(.secondary)
                }
                .font(.subheadline)
                .monospacedDigit()
                .lineLimit(1)
                .fixedSize()

            if action != nil {
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.vertical, 8)
        .contentShape(Rectangle())
    }

    /// Width of the filled bar. A nonzero count is at least `minimum` wide, so it reads as a
    /// dot rather than a hairline.
    static func fillWidth(count: Int, maxCount: Int, trackWidth: CGFloat, minimum: CGFloat) -> CGFloat {
        guard count > 0, maxCount > 0 else { return 0 }
        let fraction = min(CGFloat(count) / CGFloat(maxCount), 1)
        return max(trackWidth * fraction, min(minimum, trackWidth))
    }
}

// MARK: - LocalityListSection

private struct LocalityListSection: View {
    let title: String
    var visitedSummary: String? = nil
    let emptyText: String
    let data: [LocalityStats]
    var onNavigate: ((MapNavigationTarget) -> Void)?
    var dismiss: () -> Void
    let onCollapse: () -> Void

    var body: some View {
        GroupBox {
            if data.isEmpty {
                Text(emptyText)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                VStack(spacing: 0) {
                    if let visitedSummary {
                        Text(visitedSummary)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.bottom, 8)
                    }
                    LocalityRowList(data: data, onNavigate: onNavigate, dismiss: dismiss,
                                    onCollapse: onCollapse)
                }
            }
        } label: {
            Text(title)
                .font(.headline)
        }
    }
}

// MARK: - LocalityRowList

/// The rows of a locality list, capped at `rowLimit` behind a Show More / Show Less button.
struct LocalityRowList: View {
    /// Maximum rows shown while collapsed.
    static let rowLimit = 10

    let data: [LocalityStats]
    var onNavigate: ((MapNavigationTarget) -> Void)?
    var dismiss: () -> Void
    /// Called after Show Less has collapsed the list.
    let onCollapse: () -> Void

    @State private var showAll = false

    var body: some View {
        let visible = Self.visibleRows(data, showAll: showAll)
        VStack(spacing: 0) {
            ForEach(visible) { stat in
                LocalityRow(
                    stat: stat,
                    maxCount: data.first?.count ?? 1,
                    action: onNavigate.map { navigate in {
                        navigate(MapNavigationTarget(center: stat.center, span: stat.span))
                        dismiss()
                    }}
                )
                if stat.id != visible.last?.id {
                    Divider()
                }
            }
            if Self.needsShowMoreButton(data) {
                Divider()
                Button {
                    withAnimation { showAll.toggle() }
                } label: {
                    Text(Self.buttonTitle(rowCount: data.count, showAll: showAll))
                        .font(.subheadline)
                        .fontWeight(.medium)
                        .foregroundStyle(Color.accentColor)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        // Scroll once the collapsed layout exists, not against the expanded one.
        .onChange(of: showAll) { _, expanded in
            if !expanded { onCollapse() }
        }
    }

    /// The top `rowLimit` rows while collapsed, all of them once expanded.
    static func visibleRows(_ stats: [LocalityStats], showAll: Bool) -> [LocalityStats] {
        showAll ? stats : Array(stats.prefix(rowLimit))
    }

    static func needsShowMoreButton(_ stats: [LocalityStats]) -> Bool {
        stats.count > rowLimit
    }

    static func buttonTitle(rowCount: Int, showAll: Bool) -> String {
        showAll ? "Show Less" : "Show \(rowCount - rowLimit) More"
    }
}
