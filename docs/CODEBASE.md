# Fog of Walk codebase guide

Implementation reference for contributors and coding agents: where code lives,
how data moves through it, and the details behind the rules in
[`AGENTS.md`](../AGENTS.md). [System architecture](SYSTEM.md) is the shorter,
enduring overview. Runtime code and tests remain authoritative. Update this guide
in the same change when behavior described here changes.

## Project layout

```
FogOfWalk/
  FogOfWalk.xcodeproj                # Synchronized folders; no shared scheme (see AGENTS.md Build & test)
  FogOfWalk/
    FogOfWalkApp.swift               # @main: creates the seven environment objects; wires recording + re-arms tracking
    ContentView.swift                # Root: MapContainerView + StatsView HUD + sheets; day-rollover listeners
    Info.plist                       # Location + motion purpose strings, UIBackgroundModes [location],
                                     # single scene, CFBundleDisplayName = $(FOG_APP_DISPLAY_NAME)
    landmarks.sqlite                 # Bundled Wikidata landmark DB (~4 MB, R-tree indexed)
    atlas_borders.bin                # Country and US state outlines for share images (~1.6 MB, Natural Earth)
    FogOfWalk.xcdatamodeld/          # Four model versions; .xccurrentversion = "FogOfWalk 4.xcdatamodel"
                                     # (v2 added Landmark + fetch index; v3 added VisitedCell.state/country;
                                     # v4 added VisitedCell.lastVisited/daysVisited)
    Models/
      GridCell.swift                 # kCellSizeMeters (50 m), CellID, GridMath
      ExplorationStore.swift         # Visited cells: Core Data + in-memory caches, today/total counts
      VisitedCell+CoreData.swift     # cellX/Y, cellSizeMeters, first/lastVisited, daysVisited, locality, state, country
      LandmarkStore.swift            # Landmark rows, bucketed discovery, one-time Wikidata-ID migration
      Landmark+CoreData.swift        # identifier (Wikidata QID), name, category, lat/lon, radius, dates
      WikidataLandmark.swift         # Value type read from landmarks.sqlite
      CellSnapshot.swift             # Immutable row-bucketed cell sets, read by the renderer off-main
      GridSettings.swift             # todayHighlight (off/discovered/visited), highlightRange (today/7/30 days), showLandmarks, fogStyle, showLocationMarker, boostVisitedAreas, adminMode (UserDefaults-backed)
      AdminUnlock.swift              # Counts the seven quick taps on Settings' Version row that turn on admin mode
      LocalityGeocoder.swift         # Reverse-geocodes cells → locality/state/country (CLGeocoder)
      DiscoveryStatsModel.swift      # Stats sheet model: counts, streaks, locality/state/country lists
      USState.swift                  # 50-state normalization for the States list
      AtlasModel.swift               # Atlas: cells grouped into cities, states and countries, all time
      AtlasBorders.swift             # Reads atlas_borders.bin; finds the state or country around a place
      BackupService.swift            # Versioned JSON export/import: merge or atomic replace
      FlightData.swift               # Finds past flights from cell dates; removes flight cells and the landmarks only they found
    Services/
      LocationService.swift          # CLLocationManager wrapper: legacy tracking, Pause When Still, Study source switching
      ExplorationRecorder.swift      # The recording path (location → cell → landmark ingest/discovery); connect()
      FlightMode.swift               # Skips samples at plane speed; reports the takeoff cells to remove
      StationaryLocationSource.swift # CLLocationUpdate.liveUpdates source (Pause When Still and Study); LocationSource enum
      TrackedTime.swift              # Hour buckets of unpaused tracking time by activity, for the Settings breakdown
      LocationStudyDiagnostics.swift # Study-only opt-in JSONL capture; shadow sample validator
      StudyMotionReference.swift     # Study-only post-run Core Motion/pedometer history query
      BundledLandmarkSource.swift    # SQLite R-tree query over landmarks.sqlite
      LandmarkSearchService.swift    # Rate-limited landmark ingest as the map region changes
    Views/
      MapContainerView.swift         # UIViewRepresentable: MKMapView + FogOverlay + native landmark annotations +
                                     # top-right marker toggle, recenter and compass buttons; Coordinator
      HeadingMapView.swift           # Foreground compass updates only the blue dot's direction pointer
      FogOverlay.swift               # FogOverlay (MKOverlay), FogRenderer (pure CG, Original), FogAppearance,
                                     # FogOverlayRenderer
      SoftFogRenderer.swift          # Trail and Spotlight styles (pure CG): blurred cell mask, texture, trail
      TrailPath.swift                # Trail geometry: cell chains, one-cell gap bridging, curve smoothing
      LandmarkAnnotationView.swift   # Lightweight annotations + reusable fixed-size discovered pins / inert "?" hints
      LandmarkInteractionFixture.swift # Debug-only in-memory map for XCUITest gestures
      LandmarkDetailView.swift       # Sheet for a tapped discovered pin
      StatsView.swift                # Bottom HUD: "N discovered/visited" (tap flips) with a range menu (Today, 7 days, 30 days, Highlight Off) and the button that opens the stats sheet
      DiscoveryStatsView.swift       # Stats sheet: Atlas, Stats and Settings tabs; the Stats screen (Swift Charts)
      AtlasView.swift                # Atlas screen (the stats sheet's first): sort picker, footprint cards per place
      AtlasFootprint.swift           # Place-card thumbnails (CG, over a cached map snapshot), atlas colours, place geometry
      AtlasShareCard.swift           # Share image: map snapshot under fog with a caption (pure CG over MKMapSnapshotter)
      AtlasShareView.swift           # Full-screen share images, swiped between places (pinch to zoom), with a look picker, Share and Show on Map
      ZoomableImageView.swift        # Pinch-to-zoom image (UIScrollView) for the full-screen share image
      SettingsView.swift             # Fog style picker, Show Landmarks and Boost Visited Areas switches; Pause When Still switch with its paused time, tracking breakdown and missed walks (normal Fog, admin mode only); Flight Mode status and Clear Flight Data, and the place Relabel progress (admin mode or Study); backup export/import; Study-only "Location Study" section; Version row and Admin Mode switch
      LocationPermissionBanner.swift # Banner for denied location or While Using → Always upgrade
  FogOfWalkTests/                    # XCTest unit tests: roughly one <Type>Tests.swift per production type, plus
                                     # FogOfWalkTests.swift (GridMath) and StudyTrackingControlTests.swift (Study OFF)
  FogOfWalkUITests/                  # Native landmark gesture regression + UI launch screenshot
docs/                                # Durable product docs; start at docs/README.md
scripts/
  fetch_landmarks.py                 # Wikidata SPARQL → JSON
  test_fetch_landmarks.py            # python3 -m unittest discover -s scripts
  make_landmarks_db.py               # JSON → SQLite table + R-tree index
  make_atlas_borders.py              # Natural Earth GeoJSON → atlas_borders.bin (see SETUP.md)
  test_make_atlas_borders.py         # python3 -m unittest discover -s scripts
  landmarks_10.json, landmarks_preview.json   # Checked-in inputs
  landmarks.sqlite                   # Byte-identical copy of the shipped DB
SETUP.md                             # Project wiring, Study build, regenerating landmarks.sqlite and atlas_borders.bin
```

## Architecture

### Two app identities

The same `FogOfWalk` target builds both apps. Behavior switches at **runtime** on bundle ID
(`Bundle.main.bundleIdentifier == LocationStudyDiagnostics.studyBundleID`). There is no
compile-time flag, so Study code is compiled into the normal binary too.

| | Normal Fog | Study app |
|---|---|---|
| Bundle ID | `com.jeremybraff.fogofwalk` (checked-in) | `com.jeremybraff.fogofwalk.study` (build override) |
| Display / product name | `Fog-Of-Walk` / `Fog-Of-Walk` | `Fog Walk Study` / `Fog-Walk-Study` |
| Tracking source | Legacy `CLLocationManager`, or `liveUpdates` while Settings → Pause When Still is on (on by default) | Persisted choice: Legacy, or `liveUpdates` ("Automatic pause/resume") |
| Extra UI | Settings → Battery: Pause When Still (admin mode only) | Settings → Location Study: source picker, tracking-OFF control, diagnostic capture/export, motion query |

The rules for Study behavior are in `AGENTS.md`; the Study build-setting
overrides are in [`SETUP.md`](../SETUP.md) section 3.

### Admin mode

Other people use Normal Fog, so Settings hides the owner's experimental and cleanup
controls, Battery, Flights and Places, unless `GridSettings.adminMode` is on. Seven taps on the
Version row at the bottom of Settings, each within two seconds of the last
(`AdminUnlock`), turn it on, and an Admin Mode switch then appears there to turn it off. It
is stored only on that phone and is not access control. Without admin mode, hidden settings
keep their defaults: each launch removes the saved Pause When Still choice before
`LocationService` reads it, and turning admin mode off switches it back on. The Study app
always shows Flights and Places.

Study diagnostic files retain their seven-day limit, including an active capture
left idle across launches. If the saved capture file has expired or was removed,
launch clears its active flag, file reference and timestamps. Location Study shows
a notice only when that capture was still running; a finished capture expiring is
silent. A new capture can be started normally; missing captures cannot be
exported or used for a motion-history query. Normal Fog does not perform this cleanup.

### Data flow

```
CLLocationManager (legacy)                       CLLocationUpdate.liveUpdates(.fitness) (opt-in)
  delegate: nonisolated → Task @MainActor,          LiveStationaryLocationSource → receiveLiveEvent
  epoch-checked, forwards locations.last            (valid, ≤15 s old, after session start, in order)
                 └───────────────► LocationService.onLocationUpdate ◄──────────────┘
                                          │
                 closure installed by ExplorationRecorder.connect in FogOfWalkApp.init (both identities)
                                          ▼
                           ExplorationRecorder.record(_:)
                             store.configure()                       (no-op after first call)
                             store.refreshForDayChangeIfNeeded()     (resets "today" at midnight)
                             flightMode.shouldRecord(location)       (a sample from a plane stops here; see Flights)
                             store.addCell(GridMath.cellID(for:))    (Core Data save + caches; onNewCell → geocoder;
                                                                      a known cell saves only on its first sample each day)
                             only when the cell is new:
                               landmarks.ingestLandmarks(near:...)   (bundled DB, once per bucket per launch)
                               landmarks.checkDiscovery(newCell:)
                             diagnostics.recordDownstream(...)       (no-op unless a Study capture runs)
                                          ▼
                           ContentView re-renders (visitedCellCount / highlightGeneration change)
                           → MapContainerView.updateUIView → Coordinator.refreshFogIfChanged(in:)
                           → fresh CellSnapshot → renderer.setNeedsDisplay()
                           (skipped in the background; one rebuild on return)
```

Other flows:
- **Launch, `FogOfWalkApp.init`** (runs even for a scene-less background relaunch):
  `ExplorationRecorder.connect` wires recording and `store.onNewCell` → `LocalityGeocoder.enqueue`,
  then `restartIfAuthorized()` re-arms already-authorized tracking. The map is not involved.
- **Launch, `.task`** (needs a scene): `requestPermissionAndStart()`, backfill untagged cells,
  then `landmarkStore.sweepAllUndiscovered` (self-heals discoveries lost to a rolled-back save).
- **Foreground** (`scenePhase == .active`): `restartIfAuthorized()` and a day-rollover check.
  `ContentView` also listens for `.NSCalendarDayChanged` and `significantTimeChangeNotification`.
- **Landmark ingest (map):** `mapView(_:regionDidChangeAnimated:)` → `LandmarkSearchService.searchIfNeeded`
  (span ≤ 1.0°, 30 s / 500 m rate limit) → `BundledLandmarkSource` R-tree query (LIMIT 500) →
  `LandmarkStore.addLandmarks(_:visitedCells:)`, which immediately sweeps the new rows against
  already-walked cells. Walking also ingests around each new cell (see Landmarks).

### Environment objects

Seven `@MainActor @Observable` objects are created in `AppServices.init` during
`FogOfWalkApp.init` (before any scene), injected at the
`WindowGroup` with `.environment(...)`, and read with `@Environment(T.self)`:

| Type | Role |
|------|------|
| `ExplorationStore` | Source of truth for visited cells, today/total counts, highlight cache; wraps Core Data |
| `GridSettings` | `todayHighlight` (cells discovered, cells visited, or off; discovered by default) with `highlightRange` (Today, 7 days or 30 days, counting today, as on the Stats screen), `showLandmarks` (pin display) and `fogStyle` (Original, Trail or Spotlight; Original is the default), `showLocationMarker` (blue dot display; on by default), `boostVisitedAreas` (larger minimum cell size when zoomed out; on by default), `adminMode` (shows Battery and Flights in Settings; off by default) |
| `LocationService` | Permission, tracking, Pause When Still, Study source/OFF control; exposes `onLocationUpdate` |
| `LocalityGeocoder` | Background reverse-geocoding queue for new and untagged cells |
| `LandmarkStore` | Landmark rows and discovery state; owns the Wikidata migration |
| `LandmarkSearchService` | Rate-limited ingest from the bundled landmark DB |
| `FlightMode` | Whether samples are coming from a plane, and since when; read by the recorder and Settings |

`LocationStudyDiagnostics.shared` is a singleton, not an environment object.
`SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor` on the app target makes every app type implicitly
`@MainActor` unless marked otherwise. The explicit annotations on these seven are redundant
but harmless.

### Location tracking

Legacy policy (`LocationService.init`), normal Fog's default and Study's Legacy arm:
`kCLLocationAccuracyNearestTenMeters`, `distanceFilter = 15` m, `activityType = .fitness`,
`pausesLocationUpdatesAutomatically = false`, background location indicator on. Auto-pause
is off on purpose: with `.fitness`, iOS paused delivery while stationary and did not resume in
the background until the app was reopened. With Always permission it runs standard updates
plus significant-change monitoring as a relaunch safety net. While Using starts foreground-only
updates and requests Always. Only the last sample of each delegate batch is forwarded, and
paths between sparse samples are never inferred.

`liveUpdates` source: `LiveStationaryLocationSource` keeps the async sequence open while
the framework reports `stationary` (breaking the loop would disable automatic resume) and holds a
`CLBackgroundActivitySession` plus `CLServiceSession(authorization: .always)`. It delivers about
once a second while moving, with no distance filter. In Study, selecting it stops the legacy
manager's location services and MapKit user location (no blue dot or follow).
The manager remains the authorization delegate. `callbackEpoch` (an `OSAllocatedUnfairLock`)
is bumped on every source/OFF switch so late callbacks from the previous arm are dropped.
Preserve it when editing delegate code.

Pause When Still (normal Fog, `pauseWhenStill`, key `com.fogofwalk.pauseWhenStill`, on
unless turned off) selects the same source through `syncSourceWithPauseWhenStill`, with three differences
from Study's arm. The blue dot and follow stay, because the map already drops its own location
request in the background. Significant-change monitoring stays on so iOS relaunches the app if
it is terminated while paused; its coarse fixes are not recorded. And the app is never left
without a tracker. Legacy tracking runs instead without Always permission, when the sequence
ends or reports that it cannot deliver (`blocked`), and when a significant-change fix lands at
least 500 m from the resting point (`showsMissedWalk`), whatever its error radius, while the
source has not reported movement. The resting point is the last accurate recorded fix once the
source reports the phone as still, cleared when the switch is turned off; it is saved under
`com.fogofwalk.pauseWhenStill.restingPoint` with the boot it was saved in, so a relaunched
process can still compare against it.
After a fallback, the live source is retried once no accurate legacy fix has moved 100 m for
`fallbackRetryDelay` (5 minutes), with the last of them as an assumed resting point, and on
each return to the foreground. A return to the foreground also replaces a sequence that may have
stalled, but only one started at least `foregroundReplacementAge` (30 seconds) earlier, so the
first activation after a cold launch keeps the source the launch started; the age uses
`CLOCK_MONOTONIC`, which keeps counting while the phone sleeps and ignores clock changes. Settings shows an Open Settings button while the
switch is on under While Using, since iOS shows the Always prompt only once. Switch changes are logged as `setting_rearm`, not `foreground_rearm`. Study
ignores the key and keeps none of these.

Missed walks: the first accurate fix (error at most 100 m) from either source that lands more
than 200 m from the resting point is logged as a `MissedWalk`, with its time and the straight-line
distance, since no route is filled in between samples. This catches both a significant-change
fallback and a late resume, and an accurate fix near the resting point clears a coarse false
alarm. A resting point the running live source did not report is only assumed: one from a
retry, which may be where the phone went underground, a fix the live source did not record, or
one from before a restart or a loss of Always permission, when nothing was tracking. It arms the
significant-change fallback but logs nothing until the live source reports the phone still with
a fresh fix. An on-time resume at the start of a drive can already be more than 200 m away, so
a faster live fix must also be farther than its speed covers in `resumeAllowance` (60 seconds),
which is 1.5 km at 25 m/s; a fix with no speed is judged at 200 m. A legacy fix after a
fallback gets no allowance, since the start was already missed. The log is kept for a week under
`com.fogofwalk.pauseWhenStill.missedWalks`, and Settings lists it under the switch.

While backgrounded with Pause When Still running, `lowerAccuracyDwell` (30 seconds) of slow
live updates near the last rest starts standard updates at hundred-metre accuracy before
suspending the live feed. Slow means under 0.8 m/s, including unknown speed, with updates at
most 15 seconds apart; near means within 60 m, with both the fix and the rest accurate to 100 m. An update without a usable fix is judged by the
last live fix, so waiting for a location indoors counts too, unless the phone has since seemed
to leave: then `lastFixIsLive` is cleared, and only a fresh fix near the rest counts. The Always and background activity
sessions stay open and significant changes remain armed.

A stretch lasts up to `lowerAccuracyStretch` (5 minutes). The live feed then runs uninterrupted
for `stillnessCheck` (90 seconds from its first update) so it can report the phone still, before another stretch can
start. How long iOS takes to do that is not documented, so every third check since the last
stationary report is long: `longStillnessCheck` (10 minutes), then 20, 30 and so on. A still phone that needs longer than
90 seconds can therefore pause up to about 20 minutes late, or later if it needs more than 10 minutes.
A replaced source starts the count over.

A stretch ends early at a speed of at least 0.8 m/s, a displacement of 40 m from entry or on
reaching 100 m from rest; both distances expand to the reported error radius if larger. It also
ends when fresh fixes have all been coarser than 100 m for `coarseFixLimit` (30 seconds), since
those cannot show a walk starting, and on a manager error or foregrounding. Cached fixes are ignored. If
no fresh fix arrives at all, only the time limit ends the stretch. While standard
updates share the delegate, a fresh fix at least 500 m away must also exceed its error radius to
trigger legacy fallback. Suspension can delay the timer, so the next callback checks elapsed time too.
Standard updates continue at normal accuracy until the first live update.
Only a fresh exit sample accurate to 25 m or better can go to the recorder during
this interval. Every fix in a batch is considered, in time order. The first 100 m or so of a
walk that starts in a stretch may still not clear fog.
The entry fix serves as the missed-walk reference; when the stretch began without a fresh fix
it is only assumed, so it arms the fallback but logs nothing. Switching off
or losing Always restores the usual manager settings. Study never switches.

Tracked time (normal Fog only): `LocationService.trackedDuration` reports what the phone was
doing while tracking was not paused in a window of up to a week (24 hours by default), as
seconds per `TrackedActivity`.
Each live update or legacy fix adds the time since the previous one, measured on `uptime`,
unless that was more than `trackedGapLimit` (30 seconds) ago or the live source reports the
phone still. `lastRestingSpot` is where the live source last reported the phone still, whatever
the fix's accuracy; unlike the resting point it is kept after the phone moves on, saved under
`com.fogofwalk.pauseWhenStill.lastRestingSpot`, and forgotten only when the switch is turned off.
A fix within `nearRestRadius` (100 m) of it, or within the fix's own error radius if larger,
counts as near where it rested; any other fix counts as walking pace or, from
`fasterThanWalking` (2.5 m/s), faster; a live update with no usable fix counts as waiting for a
location. Legacy tracking of a phone that is not moving delivers no fixes, so that time is not
counted. `TrackedTime` keeps the seconds in hour buckets for a week, saved under
`com.fogofwalk.pauseWhenStill.trackedTime` at most once a minute and whenever a pause begins.
Settings sums the four regular categories as full accuracy requested. Lower accuracy
is counted separately from entry to exit on uptime, with no gap charged again to
the next live sample. An interrupted interval is lost on process termination.
These are tracking estimates, not measurements of GPS hardware use. The full-accuracy total
is comparable with the sum of the four rows in builds before lower accuracy existed. If it falls
while paused time also falls, the checks are too short for iOS to notice a still phone.
Settings lists the totals for the past 24 hours and again for the past 7 days under the
paused time while the switch is on, or once any weekly total reaches a minute.

Paused time: a pause opens when the live source reports the phone still and closes when it
reports movement or `syncSourceWithPauseWhenStill` chooses legacy (switch off, fallback, lost
Always). A foreground replacement or a relaunched live source continues the open pause, so one
left open when iOS ended the app counts until the app runs again. Closed pauses from the past
week are kept under `com.fogofwalk.pauseWhenStill.pauses`, and the open one's start under
`com.fogofwalk.pauseWhenStill.pauseStartedAt`. Times are wall-clock. Settings shows the start of
the current pause in the status line and `pausedDuration` (the past hour, the past 24 hours and the past 7 days, each
clipped to its window) below it, refreshed each minute. Study keeps none of this.

The setting lives on `LocationService`, not `GridSettings`, because the source must be chosen
at launch before any view exists. Settings shows the switch only in admin mode; without it,
`AppServices` calls `restorePauseWhenStillDefault` first, so it stays on.

`isPaused` is true when the live source reports stationary, in either identity, or when Study
consumers are stopped. Legacy never pauses. The HUD does not show it; Settings explains a pause
through `pauseWhenStillStatus`.

### Coordinate system

`GridMath` divides the globe into a uniform grid in **degrees**, aligned to `(0,0)` at
(0°, 0°): step = `kCellSizeMeters / 111_111` degrees on both axes. `CellID(x: Int32, y: Int32)`
is the address, and conversion is pure arithmetic. Cells are therefore narrower east-west at
higher latitudes. `GridMath.cellBox(around:radiusMeters:)` compensates with `cos(latitude)` and
must stay a strict superset of the radius disc (read its doc comment before editing).
Cell size is fixed at 50 m. The `cellSizeMeters` column remains for old rows, and every fetch
filters on `cellSizeMeters == kCellSizeMeters`.

### Fog rendering

`FogOverlay` is a world-spanning `MKOverlay` added `.aboveLabels`. `FogOverlayRenderer.draw`
runs on MapKit's background tile threads and reads its `CellSnapshot` and `FogAppearance`
(style, highlight on, dark mode) under an `NSLock`. It draws the style chosen in Settings
(`GridSettings.fogStyle`). Pure drawing lives in structs so it can be unit-tested without MapKit.

**Original** (the default) is drawn by `FogRenderer`:
1. Fill the tile with fog (`systemGray`, alpha 0.92).
2. Punch a soft radial-gradient hole per visited cell using `.destinationOut`. The hole is
   solid to 70% of its radius, then fades to clear, and is drawn without
   `.drawsAfterEndLocation`, so its cost is bounded by the hole.
3. Draw a gold tint over `recentCells`: cells first visited (discovered) in the range, or every
   cell visited in it, following `todayHighlight` and `highlightRange`.

Hole radius is 0.9 × the projected cell size, floored at `kMinCellScreenPoints` (3 pt) ÷
`zoomScale`, so **visited cells stay visible at every zoom level, including world zoom**. The
renderer applies no cell-count cap. The `radius > 0.5` guards are inert because of that floor.

**Boost visited areas** (`GridSettings.boostVisitedAreas`, carried as
`FogAppearance.boostVisited`) raises that floor to `kBoostedMinCellScreenPoints` (8 pt) in
every style, read through `FogAppearance.minCellScreenPoints`. It changes nothing once cells
project larger than the floor, so it only shows at city-wide zoom and beyond. Because the
floor reaches past the cell, `draw` reads cells that far outside the tile in every style, and
`fogDirtyRect` pads a changed cell by it.

`draw` picks a tile's cells with `FogOverlayRenderer.cellQueryRanges(for:)`, which reads the
latitude and longitude ranges from the tile's corners. Don't build them from
`MKCoordinateRegion(mapRect)` as centre ± half the span: on the Mercator map a large tile's
centre lies north of its latitude midpoint, so that skips a band along the tile's southern
edge and whole cities vanish at one zoom level (`testZoomedOutTileReadsCellsNearItsSouthernEdge`).

**Trail** and **Spotlight** are drawn by `SoftFogRenderer`:
1. Fill the tile with a slate fog (lighter in light mode; darker in dark mode for Spotlight, while Trail always uses the light fog and trail colors) and a faint
   cloud texture tiled on a grid anchored to the map, so it lines up across tiles.
2. Paint each visited cell as a disc (0.78 × the projected cell size, floored at 3 pt, or 8 pt with boost) into a
   greyscale mask at half a pixel per screen point, blur it with vImage box passes (kernel
   grows with the cell size, capped; none when cells are tiny), and clear the fog through it
   with `clip(to:mask:)` and `.destinationOut`. The cost follows the tile size and the cells in
   it rather than one gradient per cell, so dense zoomed-out tiles are cheaper than Original.
3. Spotlight, while the highlight is on, clears cells outside the highlight only partly
   (`spotlightClearing`) and then clears the highlighted cells fully. With the highlight off it shows
   every visited cell clear.
4. Trail strokes a cased curve through the highlighted cells (every cell in the range, so a 7- or
   30-day range draws a network of the routes walked), 2.5 to 7 pt wide on screen. `TrailPath`
   links neighbouring cells (diagonals only when no orthogonal cell links them), joins two loose
   ends at most one missing cell apart when each is the other's nearest (decided from nearby
   cells alone, so tiles agree) so a skipped location sample leaves no hole, splits the
   links into chains at junctions, and draws each chain as a quadratic B-spline after one
   relaxation pass that evens out the staircase of cell centres. Chain ends stay on their cells
   and a lone cell is a dot. Bridging is drawing only: it never changes which cells are visited.

A soft-style cell reaches `SoftFogRenderer.reachPoints(cellPoints:)` from its centre: the disc,
the blur (four box passes spread `2 × (kernel − 1)` mask pixels, up to 56 pt) and the trail
casing, or `TrailPath.contextCells` (four) cells if that is more, so the trail can bridge and smooth across a seam. `draw` reads cells that far outside the tile, and the mask is padded by the blur's
reach, so tiles drawn separately match at their seams
(`testTiledRenderingMatchesOneRectangleAcrossASeam`). Discs are painted straight into the
mask's pixels (an antialiased edge, keeping the larger value where discs overlap): filling
thousands of overlapping ellipses as one Core Graphics path takes seconds. `clip(to:mask:)` treats the bitmap's last row as the top of the
tile, so rows are flipped, which `testOffCentreCellClearsInPlace` checks.

`Coordinator.invalidateFogTiles()` is the only way to push new state to the renderer.
`updateUIView` calls it through `refreshFogIfChanged(in:)` when the cached cell count,
`recentCellsGeneration` or the `FogAppearance` changes. When only a few cells were added or
entered or left the highlight (`maxPartialRedrawCells`), it redraws just their squares padded by
one cell or that reach at the current zoom, whichever is larger; walking therefore no
longer redraws every visible tile per new cell. A style, highlight on/off or dark-mode change,
removed cells (import or reset) or a large change redraws everything. The padding uses the
zoom at the time of the push; if MapKit has kept tiles from a farther-out zoom, a soft edge
reaching past that area can stay cut until those tiles next redraw. A snapshot re-indexes every visited cell, so in the
`.background` scene phase the refresh is skipped; the phase change on return re-runs
`updateUIView`, which rebuilds once. `updateUIView` also turns `showsUserLocation` off in the
background and restores it with the previous tracking mode (`pauseLocationDisplay`), so MapKit
keeps no location request of its own while the app is away. Recording is unaffected.
Recording happens outside the map, so `ContentView` passes `visitedCellCount` and
`highlightGeneration` (and `LandmarkMapView` passes `fogStyle`) as inputs to guarantee SwiftUI
re-runs `updateUIView`. Keep those inputs if you restructure the view. The recenter button requests only `.follow`, including repeated taps, so turning the phone
never rotates the map. From farther out than `neighborhoodMeters` (1.5 km across the narrower
side) it first zooms to that width around the user and enters follow when the zoom ends
(`followsAfterRecenterZoom`); closer zooms are kept. The eye button to its left toggles
`showLocationMarker`, which hides the user-location annotation view only: MapKit's user
location, follow and recording keep running. Study's location-display switch hides both buttons. `HeadingMapView` uses a separate heading-only `CLLocationManager`
to rotate a pointer around MapKit's native blue dot. It starts only with location permission,
heading hardware, a visible window, an active scene and `usesMapLocation` enabled; backgrounding,
removing the map or Study OFF/live-source selection stops it and clears the pointer. It never
requests locations or feeds recording. Manual map rotation is still supported; the pointer
compensates for the camera heading and the adaptive compass resets north. The recenter
button shows an outline arrow when not following and a filled arrow when following.
Scene geometry observation handles orientation changes even without a layout pass.
Heading callbacks carry a session ID across the actor hop: the first cached reading in
a new session is accepted, and callbacks queued in a previous session are rejected.

Fog and landmark annotations pan and zoom natively. `LandmarkAnnotationView` keeps each
icon and label at a fixed screen size and orientation. There is no sibling pin surface or
manual gesture transform. At settle, `Coordinator.refreshLandmarks` diffs lightweight
annotations by Wikidata ID, reusing retained annotations and updating visible discovery
styling in place. A `LandmarkMapView` child observes `LandmarkStore.renderGeneration` and
the display setting and passes them as explicit representable inputs. This includes
count-neutral Core Data edits without making the root screen observe every landmark change.
Generation advances on landmark context changes and cache reloads.

### Landmarks

- Data: `landmarks.sqlite` (14,943 Wikidata items in 10 categories). Rows are copied into Core
  Data when the map shows a region, and by `LandmarkStore.ingestLandmarks(near:from:visitedCells:)`
  around each newly walked cell. The walk-time path caches each successfully ingested
  32×32-cell bucket per launch and retries failed inserts on later new cells, covering
  `maxDiscoveryRadius`, so landmarks are discovered during the walk even with no map on screen.
- Discovery hot path: `checkDiscovery(newCell:)` looks up undiscovered landmarks in 32×32-cell
  buckets (`LandmarkStore.bucket(for:)`, `>> 5`) within `maxDiscoveryRadius`, then does an
  equirectangular distance check. Its cost must not grow with the visited set. Tests assert this
  through `lastDiscoveryProbeCount`.
- Categories: a new category needs entries in `LandmarkStore.categoryRadius`,
  `LandmarkAnnotationView.categoryIcon`, and `LandmarkDetailView.categoryLabel`.
- Rendering selects the existing `landmarks(in:)` visible result first, then fills spare
  capacity from a region with twice the visible span. Buffer-only discoveries precede
  buffer-only hints when capacity is tight. The visible >1-degree gate still hides pins;
  padding reads only already-ingested rows and never expands ingest. The installed set,
  including padding, is capped at 300. One pass scans the stored rows into bounded
  candidate arrays. Views use required display priority without clustering. Hints are
  disabled, ignore touches and sit below discovered pins. Discovered pins preserve the
  old 30-point hit radius centred on the drawn icon; wide name labels pass touches
  outside that circle. The user location view sits above discovered pins, including
  during selection. Selections open details and immediately deselect so repeated taps
  work. The delegate supplies resolved map traits before the first bitmap draw;
  unresolved traits defer drawing until attachment supplies the appearance; an attached
  view falls back to its own appearance. Attachment also redraws a pin that changed while
  detached. Deferred views stay disabled and outside accessibility until drawn; reuse
  clears old geometry. Interaction state is reapplied even when the bitmap is unchanged.
  A real-MapKit regression anchors a deferred view the production delegate configured,
  fresh or hand-recycled; it does not exercise MapKit's own reuse queue.
- Coupled limits: `GridMath.maxIngestSpanDegrees` (1.0°) ↔ `BundledLandmarkSource` `LIMIT 500`
  (re-measure density before raising the span). `LandmarkStore.maxRenderedPins` = 300.
- A region crossing ±180° queries two longitude ranges in one statement, so rows stay unique
  and `LIMIT 500` caps the merged result.
  Visible and buffered pin selection use wrapped longitude deltas so the returned
  landmarks on the far side remain eligible for display.
- `showLandmarks` is **off by default**, switched in Settings (Show Landmarks). Discovery always runs,
  and only pin display is gated (`Coordinator.refreshLandmarks`). Check the toggle before suspecting
  a discovery bug.
- **Wording:** in the UI, "discovered" means a cell first visited (the map's discovered/visited switch,
  Discovery Stats), and landmarks are "found". The code keeps `discovered` for landmarks
  (`isDiscovered`, `totalDiscovered`, `restoreDiscovered`), so don't rename those when editing UI text.
- If `landmarks.sqlite` is missing or unreadable, `LandmarkSearchService.bundledSource()` logs one
  line and falls back to `EmptyLandmarkSource`; landmarks then silently do nothing.

### Backup export/import

`BackupService` (`Models/BackupService.swift`) is a stateless `enum`. It encodes and decodes a
versioned JSON `BackupPayload` holding `visitedCells` plus discovered `landmarks`
(`identifier` + `firstDiscovered` only, since metadata is re-derived from the bundled DB on
import). `BackupPayload.currentSchemaVersion` is `3`. Files with any `schemaVersion <= current`
decode (new fields are optional and default to `nil`, as `state`/`country` did in v2 and
`lastVisited`/`daysVisited` did in v3). A cell without them imports with `lastVisited` equal to
`firstVisited` and one day. Only files from a newer version are rejected. A sample
`visitedCells` entry:

```json
{
  "cellX": 1,
  "cellY": 2,
  "cellSizeMeters": 50.0,
  "firstVisited": "2023-11-14T22:13:20Z",
  "lastVisited": "2024-02-03T09:00:00Z",
  "daysVisited": 4,
  "locality": "Springfield",
  "state": "Illinois",
  "country": "United States"
}
```

Settings decodes the chosen file before showing inline **Merge** and **Replace** choices.
Import errors also appear inline, so file-picker dismissal never presents another modal.
Merge retains its existing behavior: `ExplorationStore.addCells(_:)` inserts missing cells and keeps the
earlier `firstVisited` date, the later `lastVisited` and the larger `daysVisited` (adding counts
would double-count shared days) without replacing existing labels. A successful merge rebuilds
the active highlight using its stored cutoff, including date-only merges.
`LandmarkStore.restoreDiscovered(_:)` marks known identifiers discovered, keeps the earlier
date, and skips unknown identifiers. These two merge saves are not jointly atomic.

Replace requires a second destructive confirmation explaining that existing map squares,
labels and discovered landmarks will be replaced. `BackupService.replace` deletes the old
cells, inserts the file's cells with their dates, sizes and labels, and resets landmark
discovery to the file's identifiers and dates. As with Merge, a missing cell visit date uses
the import clock and a missing landmark discovery date uses the file's export time.
Undiscovered reference metadata is retained. Missing landmark metadata is loaded by identifier
through the app-owned bundled source; an unresolvable identifier or duplicate record rejects the replacement before any mutation.
Empty backups intentionally clear all exploration and discovery history. Replacement only
updates landmark properties whose target state or date differs, avoiding writes to unchanged
reference rows. Reference insertion shares its field mapping with ordinary landmark ingest.

The normal launch self-heal still re-derives discoveries from the retained visited cells.
An omitted landmark near a retained cell can therefore be rediscovered on a later launch,
with that launch's date. Both the import footer and destructive alert explain this.
Removing a flight must remove its supporting visited cells as well as its discoveries;
Replace does not persist a discovery exclusion list.

Both stores must share the same clean `viewContext`. Geocoder failure recovery preserves
pre-existing unsaved edits: it refreshes only touched cells and restores their prior pending
values. A whole-context rollback is used only if the context was clean before the cluster's
synchronous label writes. A failed geocoder write does not leave its own edits blocking
import; other pending changes produce an error asking for a restart. Replacement uses
ordinary managed-object deletes and one save for both entities, with rollback on failure. It never uses batch deletes
or invokes new-cell recording/geocoding callbacks. Cache reloads happen after success: cell
and today counts, the active highlight (advancing its generation even with highlighting off
or unchanged cell count), landmark counts, and the undiscovered spatial index. The map
observes those generations; Discovery Stats queries the updated context when opened.
Decode or save failures leave history unchanged, and cancellation never invokes an import.
The Replace summary uses the reloaded current-grid counts and handles singular/plural labels.

`SettingsView` exports through `ShareLink` and imports through `.fileImporter`. Backup is
manual only: there is no CloudKit or automatic sync.

### Flights

Flights are not exploration. `FlightMode` (both identities) is asked about every sample in
`ExplorationRecorder.record` before it becomes a cell:

- The second sample in a row at `entrySpeed` (100 m/s, 360 km/h) or more starts flight mode.
  That is faster than any car or high-speed train; the first such sample is skipped but may
  be a position error. So may the second, as the return from that error, so the phone must
  also have moved at `entrySpeed` from where it was before the first. Flight mode lasts until a sample slower than `exitSpeed`
  (30 m/s), so the slower descent and landing roll are skipped too and recording resumes while
  taxiing. Samples in between add no cell, find no landmark and are not passed to
  `recordDownstream`.
- Speed is the sample's own when it reports one. Otherwise it is derived from the distance to
  an earlier sample at least `minimumDerivedInterval` (10 s) before, as a range: either fix
  may be off by its error radius. The slowest speed in the range must reach `entrySpeed` to
  count as flying and the fastest must be under `exitSpeed` to count as landed, so a coarse
  fix does neither. A sample whose speed is unknown changes nothing: it is skipped in flight
  and recorded otherwise.
- The takeoff run and climb are slower than `entrySpeed`. `FlightMode` keeps the cells first
  visited at `takeoffSpeed` (40 m/s) or more, and starting flight mode returns those from the
  `takeoffWindow` (10 minutes) before the last recorded sample for the recorder to remove. A
  sample without a speed counts at the speed known up to 10 s before it. Known cells
  revisited during a takeoff keep that day's visit.
- The start time is saved under `com.fogofwalk.flightMode.since`, so an app relaunched during
  a flight stays in flight mode. Flight mode still on after `maximumFlight` (24 hours) ends
  at the next sample. Settings shows On or Off and the start time. There is no switch.
  Changes are logged to a Study capture as `flight_mode`.

`FlightData.remove(cells:from:landmarkStore:)` deletes cells and returns to not found every
landmark that was within its radius of a removed cell and is within reach of no remaining one
(`LandmarkStore.landmarksFound(onlyNear:keeping:)`). It chooses by position because a landmark
over a flight's cells may have been found later, when the map first showed it. Like Replace it
uses ordinary deletes and one save on the shared context, rolls back on failure, and then
reloads both stores' caches, so the map repaints.

**Clear Flight Data** in Settings runs `FlightData.scan`, which reads flights from the cells'
`firstVisited` times (`findFlights`), since no speed is stored:

1. Cells are sorted by time. Six or more within a second are dropped from the scan: a backup
   import dating undated cells, whose times say nothing about movement.
2. Speed is measured between anchor cells at least `speedWindow` (30 s) apart, because cells a
   second apart are a 50 m grid step from their true distance. The last cell before a gap of
   that length is always an anchor, so cells before a gap are measured with their own stretch.
3. A flight is a run of speeds all between `takeoffSpeed` and `maximumSpeed` (400 m/s) that
   reaches `entrySpeed` and covers `minimumFlightMeters` (50 km).
4. The cells between the run's two end anchors are removed. An end anchor is removed only if
   it was itself at `entrySpeed` within `certainEndInterval` (120 s) of its neighbour;
   otherwise it may be the gate, reached or left across a gap. So up to `speedWindow` of the
   takeoff run and landing roll stays, as does a burst of cells shorter than `minimumBurst`
   recorded mid-flight between two gaps.
5. A cell with a later visit (`lastVisited` after `firstVisited`) is kept, unless it has at
   most two days and that visit was also from the air: within a stretch of removed cells
   recorded without a `speedWindow` gap. A gap, or the time beside a kept end cell, may have
   been spent on the ground. The date decides even at one day, because a backup merge keeps
   the later date and the larger count. A cell flown over and walked later the same day has
   no later date and is removed: nothing stored tells the two apart.

Settings lists the flights found (place names of the kept cells either side, date, squares)
with the squares and landmarks removal would delete, offers a backup export, and removes only
after the destructive alert. Removal scans again and deletes only cells both scans list. Nothing is stored about removed flights.

### Discovery Stats

`DiscoveryStatsModel.refresh(context:)` makes one pass over all 50 m `VisitedCell`s and
produces:
- **Today**: since local midnight (the property is named `last24HourCount`, but it is not a
  rolling 24 hours).
- A 7-day chart, current and longest streaks, and estimated distance (cell count × 50 m).
- Locality lists per period, with longitude centers and spans unwrapped across the date line.
  Today starts at midnight; This Week and This Month are the last 7 and 30 days, counting
  today, so the month always contains the week.
- First walk uses the earliest non-nil visit date; incomplete rows still count in totals.
- All-time **States**, limited to the 50 US states and normalized through `USState`.
- All-time **Countries**, excluding nil, blank, and "Unknown" labels. Unresolved cells still
  contribute to exploration totals.

Locality lists sort by count descending, then by name. The stats sheet's **By Location**,
**States** and **Countries** lists share `LocalityRowList`, which caps each at
`LocalityRowList.rowLimit` (10) rows; Show More reveals the rest and Show Less collapses
back and scrolls to the section. Changing the By Location period collapses it. The model
still computes the full lists; the cap is view-only.

Tapping a locality row navigates the map through `MapNavigationTarget`. There is **no
"% of city explored" feature**: it was removed along with `ExplorationStore.totalCellCount`
in commit 938ef32, so ignore older docs that describe it.

### Atlas

The map HUD has one button, which opens the stats sheet (`DiscoveryStatsView`). The sheet
has three tabs (`StatsScreen`): **Atlas**, **Stats** and **Settings**. It always opens on the
atlas; the tab is not remembered. **Stats** is the original stats screen described under
Discovery Stats, unchanged; its model reads the cells each time it is shown. **Settings** is
`SettingsView`, which has no other way in. A backup import (Merge or Replace) or Clear Flight
Data can change the cells without changing their count, so each advances
`ExplorationStore.historyGeneration`; recording a walk does not. The sheet then rereads the
atlas and the Atlas tab drops any open share image. The
sheet owns the `AtlasModel`, so switching back keeps the atlas, and
`AtlasModel.loadIfChanged(context:cellCount:historyGeneration:)` rereads the cells only
when the visited-cell count or the history generation has changed (or the last read failed). A revisit or a newly geocoded label at the same
count reaches the atlas when the sheet is next opened. The atlas was an admin-mode prototype
until it became the default for everyone.

`AtlasModel.load(context:)` reads every 50 m `VisitedCell` once into an `Atlas`, which groups
them into cities, states (the 50 US states through `USState`) and countries (resolved
labels). A cell without a label is left out of that level's places. It stores nothing new. Three rules differ from the stats lists, because a wrong
grouping here draws a wrong map: a city is a locality name within its state and country, so
two Portlands are two cards (cells still waiting for a state and country join the largest
city of that name); the geocoder's "Unknown" locality is not a city; and a state label
counts only where `USState.couldContain` says a US state could be, since other countries
reuse the abbreviations. The atlas is all time only. Each place has its **areas** (cells)
and its **days**, the different days it was walked (`AtlasDays`). Nothing records that
directly, so it is estimated: every local day on which one of its cells was first or last
walked counts once, and a place has at least as many days as its most-walked cell
(`daysVisited`). A day spent only on streets already walked, and neither their first nor
their latest visit, is missed. A drive across a large city counts one day. The days only order the cards and
are not shown, since they can undercount. Areas are also
given in square kilometres (`GridMath.squareKilometers(of:)`: 0.0025 km² × cos(latitude)
per cell, because the grid is uniform in degrees).

`AtlasView` shows a sort picker (Most popular, the default, sorts by days; Most discovered
by areas; the other breaks ties), Cities, States and Countries tabs, and a grid of place
cards showing each place's areas. `AtlasFootprint` draws each card's thumbnail from the place's cells
in their true relative positions, as white squares on plain fog. That plain thumbnail shows
first. `AtlasFootprint.map(of:)` then photographs the hybrid map (satellite with names)
over the same ground (`layout(of:).mapRect`) with `MKMapSnapshotter` as the card scrolls into
view, keeps it in memory for the life of the app, and the card is redrawn in the share
image's Original look (`AtlasFootprint.style`), drawn by the same `AtlasShareCard.drawFog` so
the clearings and their rim glow the same way. Offline, the plain thumbnail stays.

Tapping a card opens `AtlasShareView` full screen on black straight away, with a spinner
until the image is ready. It is a paged `TabView` over the places in the Atlas's current
order, so swiping sideways moves to the next or previous place. After each swipe or change
of look it makes the image on screen, then those either side, so the next swipe usually
finds its image ready; images more than two places away are dropped to save memory. The
page keeps the same views while its image is made, only hiding the spinner: swapping a
page's views made the pager redraw the page on screen with a fade, and while it settled
after a swipe, stop part way between two places. Each
place's file goes in its own folder, so places that share a name do not overwrite each
other's. `AtlasShareCard.image(for:cells:)` photographs the
look's satellite map with `MKMapSnapshotter` (it needs the network) and `render` draws over it: dark
translucent fog with a cloud texture and a rim glow, a clearing per visited cell, and a caption with
the place's name, areas, square kilometres, state and city counts and first-visit month.
The image takes whichever of four shapes the framed ground covers most of
(`size(forGroundAspect:)`, `coverage(groundAspect:size:)`): 9:16 at 1080 × 1920 (`tallSize`) for
New Jersey, 2:3 at 1080 × 1620 (`uprightSize`) for France, 4:5 at 1080 × 1350 (`size`) for
New York, and 16:9 at 1920 × 1080 (`wideSize`) for Pennsylvania. In the portrait shapes the
wordmark and caption keep their heights, so a taller image gives the place the extra room
(`contentBand(for:)`). The wide image has a shorter caption band (`wideCaptionHeight`), with
the name on the left (cut short with an ellipsis if it still does not fit at its smallest)
and the numbers and wordmark on the right, so the place reaches the top.
A long walk in a city takes a shape the same way.
`frame(for:level:border:)` returns the size with the map rectangle, and fits the place's cells
between the wordmark and the caption. For a state or country, `AtlasBorders.border(around:level:)`
finds the outline holding most of a sample of its cells (or the nearest within 20 km, as the
simplified coasts can miss a harbour, a tie going to the first in the file). The frame also
holds the rings walked in and the border's main ring when it is within 500 km
(`AtlasBorder.frame(around:)`), so a state walked in one town shows all of itself, Corsica is
shown with mainland France, and Hawaii is not shown with the lower 48. The border only frames
the image and is not drawn: a drawn line showed how far the clearings of a place spill over
its border (walks are grouped by reverse-geocoded place, not by the outline). Borders under
10 km across (`smallestFramingMeters`) do not frame the image: Natural Earth draws Monaco
nearly twice its size, so Monaco is framed like a city and the ground walked fills the image.
Without a border that frames, as for a city, the frame never shows less ground than
`minimumMeters(for:)`: 1 km for a city, about the 24 cells a place card's thumbnail shows at
least, so a short walk fills the image as it fills the card. A walk gets a 24% margin
(`walkPadding`); a border gets 6% (`borderPadding`), so it nearly meets the image's edges. The bundled outlines load once,
on the first state or country image (about a tenth of a second in a simulator debug build).
When cells project smaller than half a point (`regionalCellSize`),
clearings get a larger floor and a halo so each visited town glows. The image is written as a JPEG to the
temporary directory for `ShareLink`. All of this runs on the main actor, so a place with
tens of thousands of cells holds the screen while its image is drawn. The image is a
`ZoomableImageView` (a `UIScrollView`), fitted in portrait with room clear above and below
for the close button and the bar inside the safe areas (`AtlasShareView.fitMargin`), so a
9:16 image is not under them. In landscape the image fills the height and the bar and close
button are hidden, so a 16:9 image fills the turned phone:
pinch or double-tap to zoom up to 4×, drag to pan; a
tap zooms back out, or returns to the Atlas when not zoomed, as does the close button. A
small bar along the bottom holds the look picker, Share and Show on Map. Show on Map reuses
the stats lists' `localityGeometry`; it closes the image first and `AtlasView` sends the
map there once it has gone.

The full-screen image offers two `AtlasShareStyle` looks and makes an image per look on
demand: Original (the hybrid map, satellite with names, under dark blue fog; the default) and
Vivid (satellite pictures alone under near-black fog, with richer colour in the clearings).
A look names its map, the colour strength in the clearings (`adjusted`, Core Image; the
clearings get a picture of their own only when it differs), the fog colour and the rim glow.
Card thumbnails use Original.

## Implementation details

- **Core Data load failure.** Only an unreadable store
  (`ExplorationStore.isUnreadableStoreError`: corrupt or not a database, or a model change
  migration can't handle) is reset. `ExplorationStore.init` then copies the store and its
  `-wal`/`-shm` sidecars to `<name>.corrupt-<timestamp>` (never overwriting an older copy),
  destroys the store, retries, and sets `recoveryNotice`. Any other load error (I/O,
  permissions, file protection, disk full) may be transient: the store is left untouched.
  Generic migration errors alone never authorize a reset; underlying and detailed causes
  are classified first, and unknown or mixed failures preserve storage.
  That case, a failed backup and a failed reset all leave `loadError` set, which disables
  writes; recovery never falls back to deleting originals, and `ContentView` shows a storage
  error instead of claiming history was reset. The copies are recoverable only by hand. A model
  change that lightweight migration can't infer takes the reset path, so the user's history is
  reset.
- **Concurrency settings:** `SWIFT_VERSION = 5.0` (isolation violations are warnings),
  `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor` (app target only), and
  `SWIFT_APPROACHABLE_CONCURRENCY = YES`. Under approachable concurrency a plain
  `nonisolated async func` called from the main actor still runs on the caller's actor;
  reaching the global executor needs `@concurrent` or `Task.detached`. The fog render path
  (`FogOverlayRenderer.draw` → `FogRenderer`/`CellSnapshot`/`CellID`/`GridMath`) runs off-main
  even though those types are inferred `@MainActor`. That works only because Swift 5 mode
  doesn't enforce isolation. Mark the path `nonisolated` before any Swift 6 migration.
- **Known compiler warnings (don't add more):** the app target has three:
  1. `CellID`'s main-actor `Hashable` conformance is used in `CellSnapshot.init`.
  2. `LandmarkStore.maxRenderedPins` is used as a default argument.
  3. `EmptyLandmarkSource()` is used as a default argument in `LandmarkSearchService.init`.

  The test target has about 140 Swift 6-mode concurrency warnings (captured `var`s in
  `MainActor.run` closures, isolated conformances). They are pre-existing.
- **Product rename at the build-settings level.** `PRODUCT_NAME = "Fog-Of-Walk"`,
  `PRODUCT_MODULE_NAME = FogOfWalk`, and `TEST_HOST` points at `Fog-Of-Walk.app`, so the bundle is
  `Fog-Of-Walk.app` while `@testable import FogOfWalk` still resolves. If a rename breaks this
  pairing, `xcodebuild test` fails with a scheme-membership message (see Build & test in `AGENTS.md`).
- **Code with no production caller:** `GridMath.cells(in:)`/`cellBounds(in:)` (the 10,000-cell
  cap, used only by tests), `ExplorationStore.deleteAllCells`/`visitedCellCount(in:)`, and
  `Coordinator.replaceFogOverlay`. The running app has no individual history editor. That is a
  known gap for individual edits; confirmed backup replacement can replace the whole history, and Clear Flight Data removes flights.
- **Permission UI:** `LocationService.permissionPrompt` (`.denied` or `.upgradeToAlways`) drives
  `LocationPermissionBanner`. Dismissal is per prompt, so a later different problem still shows.
- **Geocoding queue:** at most `LocalityGeocoder.maxQueueSize` (200) clusters. Newly walked
  cells go ahead of launch backfill and, when the queue is full, displace the newest backfill
  cluster (its cells stay untagged for a later launch). A walked cell joins a waiting walked
  cluster for the same area instead of adding one.
- **Geocoding:** walked cells and the launch backfill group cells into
  `LocalityGeocoder.clusterDegrees` (500 / `GridMath.metersPerDegree`) clusters, about
  500 m north-south and narrower east-west away from the equator, and write one placemark's
  names into every nil field in the cluster. The first successful answer per cluster is
  kept for the launch and reused by walked and backfill clusters without a network request.
  This reduces requests compared with one per 50 m cell while limiting label sharing across
  town boundaries; boundaries can still cross a bucket. Failed lookups are not kept, and
  the backfill retries those cells on a later launch at the same 500 m precision. Missing
  countries remain retryable on later launches; legacy empty/"Unknown" countries are also retried and replaced only with a
  known country. Known countries are preserved. Missing state/locality still use the
  "Unknown" sentinel. `CLGeocoder` and `MKPlacemark` are deprecated as of iOS 26, which is not yet a
  warning at the 18.6 floor.
- **Relabel:** cells labelled under the old 0.5° (~55 km) clustering could carry one town's
  name across a region. `relabelLegacyCells` looks up every labelled 500 m area again,
  once, and replaces each cell's town and state together (only when the answer has both),
  keeping a known country when the answer has none. It runs after walked cells and the
  backfill, one area at a time in area order, at most one request every 2 s (Apple allows
  about 50 a minute), and stores the last area done (`localityRelabel.cursor`) so later
  launches carry on. A failed lookup pauses it for an hour, then retries that area, doubling
  the wait after each further failure up to 8 hours; an area Apple has no name for counts as
  done. `localityRelabel.done` marks
  it finished. A backup Replace, or a Merge that adds cells, clears both, since the file's
  labels may predate it. `relabelStatus` (waiting, running, paused after a failed lookup, or
  done, with areas done of the total across launches) shows as Settings → Places → Relabel
  in admin mode.
- **Shared Info.plist:** both identities ship the same plist, including the Study-worded
  `NSMotionUsageDescription`.

## Test infrastructure

- **Rendering helpers:** `renderFog(...)` lives in `FogOverlayRendererTests` and `render(...)`
  in `SoftFogRendererTests`; `FogRefreshTests` has `RecordingFogRenderer`, which records
  full and partial redraw requests;
  `RenderingTestHelpers` shares the RGBA `pixelBuffer(for:)` and top-left-coordinate
  `pixelColor(at:in:)` accessors between fog and pin tests. `LandmarkMapGeometryTests` checks real MapKit pin placement; `LandmarkInteractionTests`
  uses the Debug-only `-landmark-interaction-fixture` launch argument for real gestures on
  an in-memory map. The launch flag skips production service construction, so the fixture
  never opens the normal store or starts tracking. Fixture settings and migration flags
  are memory-only (`defaults: nil`). The fixture is excluded from Release builds.
  `LandmarkMapObservationTests` hosts SwiftUI to verify scoped, count-neutral updates;
  `LandmarkFixtureIsolationTests` covers the launch gate and unchanged standard defaults.
  `LandmarkTestSupport` holds the deadline-bounded `waitForLandmarkUI` poll and the shared
  `anchorError(of:for:in:)` placement check. `makeLandmarkCoordinator()` is memory-only
  unless a test passes `defaults: .standard`.
- **Backup import UI:** `BackupImportInteractionTests` uses the Debug-only
  `-backup-import-fixture` to exercise the production inline choices, destructive
  confirmation, cancellation and Merge. It uses view state only; the launch gate skips
  production storage, preferences and location services. The system file picker is not
  automated by this fixture.
- **Atlas after an import:** `StatsSheetTabsTests` uses the Debug-only
  `-atlas-replacement-fixture`: the production stats sheet over two fictional cells (Alder and Cedar) in memory,
  with a stand-in Settings tab that swaps Alder for another town at the same count. The launch
  gate skips production services; the fixture is excluded from Release builds.
- **Hosted tests:** unit tests run inside `Fog-Of-Walk.app`, so `FogOfWalkApp.init` (real Core Data
  store, real `CLLocationManager`) runs first. A few tests touch `UserDefaults.standard`: the
  Wikidata migration flag and `showLandmarks`.
- **iOS 26+ simulator, `@Observable` dealloc crash:** see the async test pattern in `AGENTS.md`.
- **`NSBatchDeleteRequest` on in-memory stores** raises `NSException` instead of returning an
  error. Production code checks `NSInMemoryStoreType` and falls back to `context.delete()`.
