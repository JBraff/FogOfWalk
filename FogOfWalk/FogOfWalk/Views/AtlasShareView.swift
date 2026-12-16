import SwiftUI

/// A place's share image filling the screen on black, opened straight from its Atlas card.
/// It pinches to zoom, and a tap on the image when not zoomed closes it. A small bar along the
/// bottom switches the look and offers Share and Show on Map.
struct AtlasShareView: View {
    let atlas: Atlas
    let place: AtlasPlace
    /// Closes this screen and shows the place on the map; nil where there is no map.
    var onShowOnMap: ((MapNavigationTarget) -> Void)?

    private enum Phase {
        case loading
        /// The URL is nil when the image could not be written for the share sheet.
        case ready(UIImage, URL?)
        case failed
    }

    @Environment(\.dismiss) private var dismiss
    @State private var style = AtlasShareStyle.choices[0]
    /// What has been made so far, by look.
    @State private var phases: [AtlasShareStyle: Phase] = [:]

    private var phase: Phase { phases[style] ?? .loading }

    private var saveFailed: Bool {
        if case .ready(_, nil) = phase { true } else { false }
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            content
        }
        .overlay(alignment: .topTrailing) { closeButton }
        .overlay(alignment: .bottom) { controls }
        .environment(\.colorScheme, .dark)
        .statusBarHidden()
        .task(id: style) { await load() }
    }

    @ViewBuilder
    private var content: some View {
        switch phase {
        case .loading:
            ProgressView()
                .tint(.white)
                .accessibilityLabel("Loading the image for \(place.name)")
        case .ready(let image, _):
            // A new view per look: the zooming view keeps the image it was made with.
            ZoomableImageView(image: image, accessibilityLabel: "Share image for \(place.name)") { dismiss() }
                .id(style)
                .ignoresSafeArea()
        case .failed:
            VStack(spacing: 12) {
                Text("Couldn\u{2019}t load the map. Check your connection and try again.")
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.white)
                Button("Try Again") {
                    Task { await load() }
                }
                .buttonStyle(.bordered)
                .tint(.white)
            }
            .padding(24)
        }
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
                ForEach(AtlasShareStyle.choices) { style in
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

    /// Runs when the view appears, when the look changes and from Try Again. An image already
    /// made is kept.
    private func load() async {
        let style = style
        if case .ready = phases[style] { return }
        phases[style] = .loading
        do {
            let image = try await AtlasShareCard.image(for: place, cells: atlas.cellIDs(of: place), style: style)
            phases[style] = .ready(image, AtlasShareCard.write(image, named: place.name, style: style))
        } catch {
            // Closing the screen or changing the look cancels the task; that is not a failed download.
            if !Task.isCancelled { phases[style] = .failed }
        }
    }
}
