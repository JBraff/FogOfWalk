import SwiftUI

/// A place's share image with a button that hands it to the share sheet.
struct AtlasShareView: View {
    let atlas: Atlas
    let place: AtlasPlace
    var onNavigate: ((MapNavigationTarget) -> Void)?

    private enum Phase {
        case loading
        /// The URL is nil when the image could not be written for the share sheet.
        case ready(UIImage, URL?)
        case failed
    }

    @State private var style = AtlasShareStyle.satellite
    /// What has been made so far, by look.
    @State private var phases: [AtlasShareStyle: Phase] = [:]
    /// The image shown full screen, set by tapping the card.
    @State private var fullScreenImage: FullScreenImage?

    private var phase: Phase { phases[style] ?? .loading }

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                Picker("Look", selection: $style) {
                    ForEach(AtlasShareStyle.choices) { style in
                        Text(style.title).tag(style)
                    }
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("atlasShareStyle")

                card
                    .aspectRatio(AtlasShareCard.size.width / AtlasShareCard.size.height, contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 18))

                if case .ready(let image, let url) = phase {
                    if let url {
                        ShareLink(item: url, preview: SharePreview(place.name, image: Image(uiImage: image))) {
                            Label("Share", systemImage: "square.and.arrow.up")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        .accessibilityIdentifier("atlasShare")
                    } else {
                        Text("Couldn\u{2019}t save the image for sharing.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }

                if let onNavigate {
                    Button("Show on Map") {
                        let geometry = localityGeometry(atlas.cellIDs(of: place))
                        onNavigate(MapNavigationTarget(center: geometry.center, span: geometry.span))
                    }
                }
            }
            .padding(16)
        }
        .navigationTitle(place.name)
        .navigationBarTitleDisplayMode(.inline)
        .task(id: style) { await load() }
        .fullScreenCover(item: $fullScreenImage) { item in
            AtlasFullScreenImage(image: item.image, name: place.name)
        }
    }

    @ViewBuilder
    private var card: some View {
        switch phase {
        case .loading:
            Color(AtlasShareCard.fogColor.withAlphaComponent(1))
                .overlay { ProgressView().tint(.white) }
        case .ready(let image, _):
            Button {
                fullScreenImage = FullScreenImage(image: image)
            } label: {
                Image(uiImage: image)
                    .resizable()
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Share image for \(place.name)")
            .accessibilityHint("Shows the image full screen")
            .accessibilityIdentifier("atlasShareImage")
        case .failed:
            Color(AtlasShareCard.fogColor.withAlphaComponent(1))
                .overlay {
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
    }

    /// Runs when the view appears and from Try Again. An image already made is kept.
    private func load() async {
        let style = style
        if case .ready = phases[style] { return }
        phases[style] = .loading
        do {
            let image = try await AtlasShareCard.image(for: place, cells: atlas.cellIDs(of: place), style: style)
            phases[style] = .ready(image, AtlasShareCard.write(image, named: place.name, style: style))
        } catch {
            // Leaving the screen or changing the look cancels the task; that is not a failed download.
            if !Task.isCancelled { phases[style] = .failed }
        }
    }
}

private struct FullScreenImage: Identifiable {
    let id = UUID()
    let image: UIImage
}

/// A share image filling the screen on black. Tapping anywhere closes it.
private struct AtlasFullScreenImage: View {
    let image: UIImage
    let name: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Color.black.ignoresSafeArea()
            Image(uiImage: image)
                .resizable()
                .scaledToFit()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityLabel("Share image for \(name)")
                .accessibilityIdentifier("atlasFullScreenImage")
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
        .contentShape(Rectangle())
        .onTapGesture { dismiss() }
        .statusBarHidden()
    }
}
