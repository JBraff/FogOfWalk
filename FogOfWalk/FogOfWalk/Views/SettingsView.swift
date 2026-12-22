import SwiftUI
import UniformTypeIdentifiers

struct SettingsView: View {
    @Environment(ExplorationStore.self) private var store
    @Environment(LandmarkStore.self)    private var landmarkStore
    @Environment(LocationService.self) private var locationService
    @Environment(LandmarkSearchService.self) private var searchService
    @Environment(GridSettings.self)     private var gridSettings
    @Environment(FlightMode.self)       private var flightMode
    @Environment(LocalityGeocoder.self) private var geocoder
    @Environment(\.dismiss)             private var dismiss

    @State private var exportURL: URL?
    @State private var showExportError = false
    @State private var exportErrorMessage = ""

    @State private var showImporter = false
    @State private var pendingImport: BackupPayload?
    @State private var importErrorMessage = ""
    @State private var importSummaryMessage: String?
    @State private var flightScan: FlightData.Scan?
    @State private var flightMessage: String?
    @State private var flightErrorMessage = ""
    @State private var study = LocationStudyDiagnostics.shared
    @State private var studyMessage: String?
    @State private var isQueryingMotion = false
    @State private var adminUnlock = AdminUnlock()

    /// Flights is for the owner. The Study app is the owner's only, so it always shows it and
    /// has no admin mode.
    static func showsAdminSettings(adminMode: Bool, isStudyApp: Bool) -> Bool {
        adminMode || isStudyApp
    }

    private var showsAdminSettings: Bool {
        Self.showsAdminSettings(adminMode: gridSettings.adminMode, isStudyApp: locationService.isStudyApp)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Fog Style", selection: Bindable(gridSettings).fogStyle) {
                        ForEach(FogStyle.allCases) { style in
                            Text(style.title).tag(style)
                        }
                    }
                    .accessibilityIdentifier("fogStyle")
                    Toggle("Show Landmarks", isOn: Bindable(gridSettings).showLandmarks)
                        .accessibilityIdentifier("showLandmarks")
                    Toggle("Boost Visited Areas", isOn: Bindable(gridSettings).boostVisitedAreas)
                        .accessibilityIdentifier("boostVisitedAreas")
                } header: {
                    Text("Map")
                } footer: {
                    Text("Trail draws a line through the squares in the highlight, and Spotlight leaves them fully clear. On the map, tap the count to switch between discovered and visited squares, and use the range menu to pick Today, 7 days or 30 days. Show Landmarks puts the famous places you have found on the map. Boost Visited Areas draws visited squares larger when you zoom far out, so they stand out across a whole continent.")
                }

                if !locationService.isStudyApp && gridSettings.adminMode {
                    Section {
                        let format = Duration.UnitsFormatStyle(allowedUnits: [.hours, .minutes], width: .abbreviated)
                        Toggle("Pause When Still", isOn: Binding(
                            get: { locationService.pauseWhenStill },
                            set: { locationService.setPauseWhenStill($0) }
                        ))
                        .accessibilityIdentifier("pauseWhenStill")
                        if let status = locationService.pauseWhenStillStatus {
                            Text(status)
                                .foregroundStyle(.secondary)
                                .accessibilityIdentifier("pauseWhenStillStatus")
                        }
                        if locationService.pauseWhenStill,
                           locationService.locationSource == .liveUpdates || locationService.pausedDuration() > 0 {
                            TimelineView(.everyMinute) { context in
                                let lastHour = Duration.seconds(locationService.pausedDuration(inPast: 60 * 60, now: context.date))
                                let lastDay = Duration.seconds(locationService.pausedDuration(now: context.date))
                                let lastWeek = Duration.seconds(locationService.pausedDuration(inPast: TrackedTime.retention, now: context.date))
                                Text("Paused \(lastHour.formatted(format)) in the past hour, \(lastDay.formatted(format)) in the past 24 hours and \(lastWeek.formatted(format)) in the past 7 days.")
                                    .foregroundStyle(.secondary)
                                    .accessibilityIdentifier("pauseWhenStillPausedTime")
                            }
                        }
                        if locationService.pauseWhenStill
                            || locationService.trackedDuration(inPast: TrackedTime.retention).values.contains(where: { $0 >= 60 }) {
                            ForEach([(TrackedTime.day, "24 hours", "pauseWhenStillTrackedTime"),
                                     (TrackedTime.retention, "7 days", "pauseWhenStillTrackedTimeWeek")], id: \.2) { window, name, identifier in
                                TimelineView(.everyMinute) { context in
                                    let tracked = locationService.trackedDuration(inPast: window, now: context.date)
                                    VStack(alignment: .leading, spacing: 6) {
                                        Text("Tracking in the past \(name)")
                                        let full = TrackedActivity.allCases.filter { $0 != .lowerAccuracy }
                                        LabeledContent("Full accuracy requested",
                                                       value: Duration.seconds(full.reduce(0) { $0 + (tracked[$1] ?? 0) }).formatted(format))
                                        ForEach(full, id: \.self) { activity in
                                            LabeledContent(activity.settingsLabel,
                                                           value: Duration.seconds(tracked[activity] ?? 0).formatted(format))
                                        }
                                        .foregroundStyle(.secondary)
                                        LabeledContent(TrackedActivity.lowerAccuracy.settingsLabel,
                                                       value: Duration.seconds(tracked[.lowerAccuracy] ?? 0).formatted(format))
                                    }
                                    .accessibilityElement(children: .combine)
                                    .accessibilityIdentifier(identifier)
                                }
                            }
                        }
                        if locationService.pauseWhenStillNeedsAlways {
                            Button("Open Settings to Allow Always", action: openAppSettings)
                            .accessibilityIdentifier("pauseWhenStillOpenSettings")
                        }
                        let missedWalks = locationService.recentMissedWalks()
                        if locationService.pauseWhenStill || !missedWalks.isEmpty {
                            if missedWalks.isEmpty {
                                Text("No missed walks in the past 7 days.")
                                    .foregroundStyle(.secondary)
                            } else {
                                Text("Missed walks in the past 7 days")
                                ForEach(missedWalks) { walk in
                                    LabeledContent(
                                        walk.detectedAt.formatted(date: .abbreviated, time: .shortened),
                                        value: "at least " + Measurement(value: walk.minimumDistance, unit: UnitLength.meters)
                                            .formatted(.measurement(width: .abbreviated, usage: .road))
                                    )
                                }
                            }
                        }
                    } header: {
                        Text("Battery")
                    } footer: {
                        Text("Stops locating while your phone is still and starts again when you move, which should use less battery. This is experimental. A missed walk is one whose start iOS didn't record. Its time is when tracking caught up, and its distance is a straight line, so the walk was at least that long. Tracking shows what your phone was doing while not paused: moving within 100 m of where it last rested, travelling at walking pace or faster, or waiting for a location. Lower accuracy near rest is time spent on low-power positioning instead, a few minutes at a time.")
                    }
                }

                if showsAdminSettings {
                    Section {
                        LabeledContent("Flight Mode", value: flightMode.isInFlight ? "On" : "Off")
                            .accessibilityIdentifier("flightModeStatus")
                        if let since = flightMode.since {
                            Text("Not recording since \(since.formatted(date: .abbreviated, time: .shortened)).")
                                .foregroundStyle(.secondary)
                        }
                        Button("Clear Flight Data…") { scanForFlights() }
                            .accessibilityIdentifier("clearFlightData")
                        if let flightMessage {
                            Text(flightMessage).foregroundStyle(.secondary)
                        }
                        if !flightErrorMessage.isEmpty {
                            Text(flightErrorMessage).foregroundStyle(.red)
                        }
                    } header: {
                        Text("Flights")
                    } footer: {
                        Text("Flight Mode turns on by itself when you move at airplane speed, and no squares or landmarks are recorded until you slow down after landing. Clear Flight Data looks for flights recorded earlier and shows them before removing anything.")
                    }

                    if let flightScan {
                        FlightCleanupControls(
                            scan: flightScan, exportURL: exportURL,
                            onExport: exportBackup,
                            onRemove: removeFlights,
                            onCancel: { self.flightScan = nil })
                    }

                    Section {
                        LabeledContent("Relabel", value: Self.relabelStatusText(geocoder.relabelStatus))
                            .accessibilityIdentifier("relabelStatus")
                    } header: {
                        Text("Places")
                    } footer: {
                        Text("Looks up every place labelled before 500 m areas again, while the app is open, at most one area every 2 seconds and only after newly walked squares are named. A failed lookup, usually Apple's limit, pauses it for an hour, then 2, 4 and up to 8 hours while lookups keep failing. Replacing from a backup, or merging one that adds squares, starts it over on the next launch.")
                    }
                }

                Section {
                    Button("Export Backup…") { exportBackup() }

                    if let exportURL {
                        ShareLink(item: exportURL) {
                            Label("Share Backup File", systemImage: "square.and.arrow.up")
                        }
                    }

                    Button("Import Backup…") { showImporter = true }
                } header: {
                    Text("Backup")
                } footer: {
                    Text("Export your exploration history and found landmarks to a file you control. Import can merge a backup with your history or replace it with the file's contents.")
                }

                if pendingImport != nil {
                    BackupImportControls(
                        onMerge: { importBackup(replacing: false) },
                        onReplace: { importBackup(replacing: true) },
                        onCancel: { pendingImport = nil })
                }

                if !importErrorMessage.isEmpty {
                    Section("Import Failed") {
                        Text(importErrorMessage).foregroundStyle(.red)
                    }
                }

                if let importSummaryMessage {
                    Section {
                        Text(importSummaryMessage)
                            .foregroundStyle(.secondary)
                    }
                }

                if study.isStudyApp {
                    Section {
                        Picker("Tracking source", selection: Binding(
                            get: { locationService.locationSource },
                            set: { _ = locationService.setStudyLocationSource($0) }
                        )) {
                            Text("Legacy").tag(LocationSource.legacy)
                            Text("Automatic pause/resume").tag(LocationSource.liveUpdates)
                        }
                        .disabled(study.isCapturing)
                        .accessibilityIdentifier("locationSource")
                        Toggle("Tracking off — stationary control", isOn: Binding(
                            get: { locationService.isStudyTrackingDisabled },
                            set: { _ = locationService.setStudyTrackingDisabled($0) }
                        ))
                        .disabled(study.isCapturing)
                        .accessibilityIdentifier("studyTrackingOff")
                        Text(locationService.isStudyTrackingDisabled
                             ? "Tracking OFF: no exploration is recorded. Use only while stationary."
                             : locationService.locationSource == .legacy
                                ? "Tracking ON: legacy tracking and map location are enabled."
                                : "Automatic tracking: \(locationService.studySourceStatus). The map dot and follow are disabled during this experiment.")

                        if study.isCapturing {
                            Button("Stop Diagnostic Capture") { study.stopCapture() }
                            Text("Capture running since \(study.captureStartedAt?.formatted() ?? "unknown time").")
                        } else {
                            Button("Start Diagnostic Capture") {
                                do {
                                    try study.startCapture()
                                    locationService.recordStudyTrackingState()
                                }
                                catch { studyMessage = error.localizedDescription }
                            }
                        }

                        if let url = study.currentFileURL, !study.isCapturing {
                            ShareLink(item: url) {
                                Label("Export Location Diagnostic Log", systemImage: "square.and.arrow.up")
                            }
                        }

                        Button("Query Motion History for Last Capture") {
                            queryMotionHistory()
                        }
                        .disabled(study.isCapturing || study.captureStartedAt == nil
                                  || study.captureEndedAt == nil || isQueryingMotion)

                        if let url = study.motionFileURL {
                            ShareLink(item: url) {
                                Label("Export Motion Reference", systemImage: "square.and.arrow.up")
                            }
                        }
                        if isQueryingMotion { ProgressView("Querying motion history…") }
                        if let message = study.lastError ?? studyMessage {
                            Text(message).foregroundStyle(.orange)
                        }
                    } header: {
                        Text("Location Study")
                    } footer: {
                        Text("Choose a source before recording and leave Tracking off unchecked for a walk. Selection persists after relaunch. Automatic pause/resume requires Always permission. Stop Diagnostic Capture stops logging only. Select Legacy to restore the original tracker and map dot. Logs contain precise locations and stay on this phone until exported; old files are removed after seven days.")
                    }
                }

                Section {
                    LabeledContent("Version", value: Self.versionText)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            if !showsAdminSettings, adminUnlock.tap() { gridSettings.adminMode = true }
                        }
                        .accessibilityIdentifier("appVersion")
                    if gridSettings.adminMode && !locationService.isStudyApp {
                        Toggle("Admin Mode", isOn: Binding(
                            get: { gridSettings.adminMode },
                            set: { if !$0 { turnOffAdminMode() } }
                        ))
                        .accessibilityIdentifier("adminMode")
                    }
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .fileImporter(isPresented: $showImporter, allowedContentTypes: [.json]) { result in
            handleImportResult(result)
        }
        .alert("Export Failed", isPresented: $showExportError) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(exportErrorMessage)
        }
    }

    private static let exportDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()

    static func relabelStatusText(_ status: LocalityGeocoder.RelabelStatus) -> String {
        switch status {
        case .waiting: "Not started"
        case .running(let done, let total): "Running, \(done.formatted()) of \(total.formatted()) areas"
        case .paused(let done, let total): "Paused, \(done.formatted()) of \(total.formatted()) areas"
        case .done: "Done"
        }
    }

    private static var versionText: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "\(version) (\(build))"
    }

    /// Hidden settings return to their defaults, so other users get the standard behavior.
    private func turnOffAdminMode() {
        gridSettings.adminMode = false
        flightScan = nil
        flightMessage = nil
        flightErrorMessage = ""
        locationService.setPauseWhenStill(true)
    }

    private func exportBackup() {
        do {
            let data = try BackupService.exportData(explorationStore: store, landmarkStore: landmarkStore)
            let filename = "FogOfWalk-Backup-\(Self.exportDateFormatter.string(from: Date())).json"
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(filename)
            try data.write(to: url, options: .atomic)
            exportURL = url
        } catch {
            exportErrorMessage = error.localizedDescription
            showExportError = true
        }
    }

    private func scanForFlights() {
        flightScan = nil
        flightMessage = nil
        flightErrorMessage = ""
        do {
            let scan = try FlightData.scan(store: store, landmarkStore: landmarkStore)
            if scan.flights.isEmpty {
                flightMessage = "No flights found in your history."
            } else {
                flightScan = scan
            }
        } catch {
            flightErrorMessage = error.localizedDescription
        }
    }

    private func removeFlights() {
        guard let scan = flightScan else { return }
        flightScan = nil
        do {
            // Scan again: a square walked since the list was shown is no longer a flight's.
            let current = try FlightData.scan(store: store, landmarkStore: landmarkStore).cells
            let removed = try FlightData.remove(cells: scan.cells.intersection(current), from: store,
                                                landmarkStore: landmarkStore)
            flightMessage = "Removed " + FlightCleanupControls.counts(squares: removed.cells, landmarks: removed.landmarks) + "."
        } catch {
            flightErrorMessage = error.localizedDescription
        }
    }

    private func handleImportResult(_ result: Result<URL, Error>) {
        pendingImport = nil
        importSummaryMessage = nil
        importErrorMessage = ""
        switch result {
        case .failure(let error):
            importErrorMessage = error.localizedDescription
        case .success(let url):
            let didStart = url.startAccessingSecurityScopedResource()
            defer { if didStart { url.stopAccessingSecurityScopedResource() } }
            do {
                let data = try Data(contentsOf: url)
                pendingImport = try BackupService.decode(data)
            } catch {
                importErrorMessage = error.localizedDescription
            }
        }
    }

    private func importBackup(replacing: Bool) {
        guard let payload = pendingImport else { return }
        defer { pendingImport = nil }
        importErrorMessage = ""
        do {
            // The file's labels may predate the relabel, so it runs again on the next launch.
            if replacing {
                try BackupService.replace(payload, into: store, landmarkStore: landmarkStore,
                                          landmarkSource: searchService.source)
                geocoder.resetRelabel()
                importSummaryMessage = Self.replacementSummary(cells: store.totalVisitedCount, landmarks: landmarkStore.totalDiscovered)
            } else {
                let summary = try BackupService.merge(payload, into: store, landmarkStore: landmarkStore)
                if summary.cellsAdded > 0 { geocoder.resetRelabel() }
                importSummaryMessage = "Imported \(summary.cellsAdded) new cell\(summary.cellsAdded == 1 ? "" : "s"), "
                    + "\(summary.landmarksAdded) new landmark\(summary.landmarksAdded == 1 ? "" : "s")."
            }
        } catch {
            importErrorMessage = error.localizedDescription
        }
    }

    static func replacementSummary(cells: Int, landmarks: Int) -> String {
        "Replaced history with \(cells) cell\(cells == 1 ? "" : "s") and "
            + "\(landmarks) found landmark\(landmarks == 1 ? "" : "s")."
    }

    private func queryMotionHistory() {
        guard let start = study.captureStartedAt, let end = study.captureEndedAt else { return }
        isQueryingMotion = true
        studyMessage = nil
        Task {
            do {
                let result = try await StudyMotionReference.query(from: start, to: end)
                try study.saveMotionReference(result)
                studyMessage = "Motion history saved. Review its timing and distance uncertainty before scoring a departure."
            } catch {
                studyMessage = "Motion history unavailable: \(error.localizedDescription)"
            }
            isQueryingMotion = false
        }
    }
}

/// Inline choices are visible after the file picker closes. Only a later user tap
/// presents the destructive alert, so no modal is presented from another's dismissal.
struct BackupImportControls: View {
    let onMerge: () -> Void
    let onReplace: () -> Void
    let onCancel: () -> Void
    @State private var showReplaceConfirmation = false

    var body: some View {
        Section {
            Button("Merge", action: onMerge)
            Button("Replace…", role: .destructive) { showReplaceConfirmation = true }
            Button("Cancel Import", role: .cancel, action: onCancel)
        } header: {
            Text("Ready to Import")
        } footer: {
            Text("Merge keeps your existing history. Replace uses only the cells and found landmarks in this file. Landmarks near retained visited cells may be found again on a later launch.")
        }
        .alert("Replace Existing Data?", isPresented: $showReplaceConfirmation) {
            Button("Replace", role: .destructive, action: onReplace)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("All existing map squares, their labels, and found landmarks will be replaced by this backup. Anything missing from the file will be removed. Landmarks near retained visited cells may be found again on a later launch. Export a backup first if you want to keep your current history.")
        }
    }
}

/// Lists the flights a scan found. Removal needs a tap here and then the alert's confirmation.
struct FlightCleanupControls: View {
    let scan: FlightData.Scan
    let exportURL: URL?
    let onExport: () -> Void
    let onRemove: () -> Void
    let onCancel: () -> Void
    @State private var showRemoveConfirmation = false

    var body: some View {
        Section {
            ForEach(scan.flights) { flight in
                LabeledContent(Self.title(for: flight),
                               value: flight.start.formatted(date: .abbreviated, time: .omitted))
            }
            if let exportURL {
                ShareLink(item: exportURL) {
                    Label("Share Backup File", systemImage: "square.and.arrow.up")
                }
            } else {
                Button("Export Backup First", action: onExport)
            }
            Button("Remove Flight Data…", role: .destructive) { showRemoveConfirmation = true }
                .accessibilityIdentifier("removeFlightData")
            Button("Cancel", role: .cancel, action: onCancel)
        } header: {
            Text("Flights Found")
        } footer: {
            Text("Removing these flights deletes \(Self.counts(squares: scan.cells.count, landmarks: scan.landmarks)). Squares you also visited on another day are kept, and a short stretch near an airport may remain. Export a backup first: importing it with Replace is the only way to undo this.")
        }
        .alert("Remove Flight Data?", isPresented: $showRemoveConfirmation) {
            Button("Remove", role: .destructive, action: onRemove)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This deletes \(Self.counts(squares: scan.cells.count, landmarks: scan.landmarks)) and cannot be undone without a backup.")
        }
    }

    static func title(for flight: FlightData.PastFlight) -> String {
        let squares = "\(flight.cells.count) square\(flight.cells.count == 1 ? "" : "s")"
        guard flight.origin != nil || flight.destination != nil else { return squares }
        return "\(flight.origin ?? "Unknown") to \(flight.destination ?? "Unknown"), \(squares)"
    }

    static func counts(squares: Int, landmarks: Int) -> String {
        "\(squares) square\(squares == 1 ? "" : "s") and "
            + "\(landmarks) found landmark\(landmarks == 1 ? "" : "s")"
    }
}
