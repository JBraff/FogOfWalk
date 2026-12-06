import SwiftUI

struct StatsView: View {
    @Environment(ExplorationStore.self)  private var store
    @Environment(LocationService.self)   private var locationService
    @Environment(GridSettings.self)      private var gridSettings
    @Binding var showStats: Bool
    @Binding var showSettings: Bool

    var body: some View {
        HStack(spacing: 16) {
            Button {
                gridSettings.todayHighlight = gridSettings.todayHighlight.flipped
                store.reloadHighlight(using: gridSettings)
            } label: {
                HStack(spacing: 6) {
                    Text(countText)
                        .font(.headline)
                        .foregroundStyle(gridSettings.todayHighlight == .off ? Color.primary : highlightColor)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                    if gridSettings.todayHighlight != .off {
                        Image(systemName: "arrow.left.arrow.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(highlightColor)
                    }
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel(countAccessibilityLabel)
            .accessibilityIdentifier("highlightCount")

            if gridSettings.todayHighlight != .off {
                rangeMenu
            }

            Spacer()

            if locationService.isPaused {
                Label("Paused", systemImage: "pause.circle")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            Button { showStats = true } label: {
                Image(systemName: "chart.bar.xaxis")
                    .font(.title2)
            }
            .accessibilityLabel("Discovery statistics")

            Button { showSettings = true } label: {
                Image(systemName: "gearshape")
                    .font(.title2)
            }
            .accessibilityLabel("Settings")
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
        .padding(.horizontal, 16)
    }

    /// Matches the map: the trail colour for Trail, gold otherwise.
    private var highlightColor: Color {
        gridSettings.fogStyle == .trail ? Color(SoftFogRenderer.trailColor) : Color.yellow
    }

    private var rangeMenu: some View {
        Menu {
            Picker("Range", selection: Binding(
                get: { gridSettings.highlightRange },
                set: {
                    gridSettings.highlightRange = $0
                    store.reloadHighlight(using: gridSettings)
                }
            )) {
                ForEach(HighlightRange.allCases) { range in
                    Text(range.title).tag(range)
                }
            }
            Divider()
            Button("Highlight Off") {
                gridSettings.todayHighlight = .off
                store.reloadHighlight(using: gridSettings)
            }
        } label: {
            HStack(spacing: 4) {
                Text(gridSettings.highlightRange.title)
                Image(systemName: "chevron.down")
                    .font(.caption2.weight(.bold))
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(Color.primary)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Color.primary.opacity(0.08), in: Capsule())
        }
        .accessibilityLabel("Highlight range, \(gridSettings.highlightRange.title)")
        .accessibilityIdentifier("highlightRange")
    }

    /// The highlighted cells while it is on; today's discoveries while it is off.
    private var displayedCount: Int {
        gridSettings.todayHighlight == .off ? store.todayVisitedCount : store.recentCellsCache.count
    }

    private var countText: String {
        gridSettings.todayHighlight.countText(count: displayedCount)
    }

    private var countAccessibilityLabel: String {
        gridSettings.todayHighlight.accessibilityLabel(count: displayedCount,
                                                       range: gridSettings.highlightRange)
    }
}
