# Fog of Walk system architecture

Fog of Walk is an iOS application that clears a fog-of-war overlay from Apple
Maps as the user physically explores. It represents exploration as fixed 50 m
grid cells and persists those cells locally with Core Data. Everything runs
on-device. The only network use is Apple's reverse geocoding for locality names.

## System shape

```text
CLLocationManager (legacy)   CLLocationUpdate.liveUpdates (opt-in)
            \                  /
             LocationService.onLocationUpdate
                      |
        closure wired at app launch (both identities)
                      |
             ExplorationRecorder
               -> ExplorationStore -> Core Data VisitedCell     -> LocalityGeocoder
               -> LandmarkStore    -> bundled landmarks.sqlite (ingest near new cells)
                                   -> Core Data Landmark (discovery)
                      |
             map Coordinator -> CellSnapshot -> FogOverlayRenderer (MapKit tile threads)

Map region change -> LandmarkSearchService -> bundled landmarks.sqlite -> LandmarkStore
```

`LocationService` turns Core Location callbacks into single location samples.
`ExplorationRecorder` converts each sample to a `CellID` through `GridMath`,
handles day rollover, persists a newly visited cell through `ExplorationStore`,
ingests nearby bundled landmarks, and checks landmark discovery for that cell. It
first asks `FlightMode` whether the sample comes from a plane, and records nothing
while it does. It is wired when the app launches, not by the map, so recording also works when iOS
relaunches the app in the background without a visible scene. When the map is
on screen, its coordinator publishes an immutable `CellSnapshot` to the renderer,
which draws the overlay on MapKit's background rendering threads.

## Data ownership

- `ExplorationStore` is the source of truth for visited cells and exploration
  counts. It owns Core Data access for the visited-cell history. Each cell keeps its
  first visit, its latest visit and the number of local days it was walked. A repeat
  sample writes only the first time it enters a known cell each day, so standing still
  or walking a familiar route does no further Core Data work that day.
- `LandmarkStore` owns landmark rows copied from the bundled Wikidata database
  and their discovery state. Rows are copied when the map shows a region and
  around each newly walked cell. Successful walk-time ingests are cached per launch;
  failed inserts reset the identifier cache, leave their areas retryable, and are
  logged as `landmark_ingest_failed` in a Study capture.
- `LocalityGeocoder` annotates visited cells with locality, state, and country
  for the statistics sheet. Cells share one lookup per launch in roughly 500 m
  degree-based areas (500 m north-south, narrower east-west away from the equator),
  so a walk does not make a network request per cell. Newly walked cells are geocoded
  ahead of the launch backfill of older untagged cells, which uses the same areas, so
  a failed walked lookup retried later keeps that precision. Country statistics exclude unresolved labels without
  removing visits from exploration totals. Missing countries (including legacy empty or
  "Unknown" labels) are retried by the bounded backfill on later launches and replaced
  only when a country is returned; existing known labels are preserved.
- `GridSettings` owns persisted presentation settings. Its default storage is standard
  UserDefaults; isolated fixtures can select memory-only settings.
- `FlightMode` keeps flights out of the history: two samples in a row at 360 km/h or more start
  flight mode, which lasts until speed falls to taxiing pace, and the faster cells from the
  takeoff just before are removed. `FlightData` finds flights recorded earlier from the
  cells' visit times for Settings' Clear Flight Data, and removes flight cells together
  with the landmarks only they found, in one Core Data save.
- `BackupService` performs manual, versioned export/import of exploration and discovery
  state. Settings offers Merge, preserving existing history, or Replace with a second
  destructive confirmation. Replace writes the file's cells, labels and found landmarks
  in a single Core Data save; decode, resolution or save failures leave history unchanged.
  Missing visit/discovery dates use the same defaults as Merge. The normal launch sweep can
  rediscover omitted landmarks near retained cells; replacement does not suppress later discovery.
  Successful imports refresh the relevant caches, including active highlights; Replace also
  advances the fog generation when cell counts are unchanged or highlighting is off.
  It does not provide automatic sync.

## Two app identities

One Xcode target builds both the normal app (`com.jeremybraff.fogofwalk`) and
an isolated **Study** app (`com.jeremybraff.fogofwalk.study`, set through
command-line build-setting overrides). Study behavior is selected at runtime by
bundle ID. That covers the alternative location source, a tracking-OFF control,
opt-in local diagnostic capture, and post-run motion history. The normal app ignores
those Study settings. It uses legacy tracking unless its own Pause When Still switch is on.

## Concurrency and rendering

The app target defaults to `MainActor`. The location service's delegate callbacks
return to the main actor before mutating app state. A callback epoch discards
late callbacks from a previous Study source or OFF state. MapKit renders fog
tiles on background threads, so `FogOverlayRenderer` reads only the immutable
`CellSnapshot` under its lock. Visited cells are drawn at every zoom level with
a minimum on-screen radius of 3 points. Landmarks are lightweight native MapKit
annotations with reusable custom views above the fog. Their icons and labels keep a
fixed screen size and orientation during map movement. Hints are disabled and ignore
all touches; discovered pins sit above them and retain a 30-point hit radius centred
on the drawn icon. The user location dot and heading pointer sit above discovered pins,
including during selection. Wide labels do not claim touches outside the icon circle.
Discovered pins open details and deselect immediately to allow repeated taps. Initial
rasterization uses resolved map traits; unresolved traits defer drawing until attachment.
Pre-window preparation reuses a resolved bitmap until the view's actual appearance changes.
An attached view with unresolved supplied traits uses its own appearance, and attachment
redraws a pin whose data changed while detached. Deferred views stay disabled and outside
accessibility until drawn; reuse clears their old geometry. Interaction state is reapplied
even when the bitmap is unchanged. The user-location view owns its stacking priority, and
the delegate reapplies it when dequeuing a view.

At settle, the coordinator preserves the existing visible-region selection, then fills
spare capacity from already-ingested landmarks within twice the visible span. Visible
pins take priority over buffer candidates; discoveries take priority over hints when a
region's candidates exceed capacity. The full installed set stays within 300 annotations,
with required display priority and no clustering. The >1-degree gate uses the visible
region. Padding never expands ingest requests. Selection scans the stored landmark array
once into bounded candidate groups. A dedicated `LandmarkMapView` child observes a render
generation, advanced for landmark context changes (including count-neutral edits) and cache
reloads, plus the display toggle. It supplies explicit representable inputs so only the map
needs a landmark refresh. No manual bitmap transform or mid-gesture refill is used.

For Debug gesture tests, the fixture launch gate runs before production `AppServices`
construction. The fixture opens only its own in-memory store, uses memory-only preferences
and creates no production location services. The backup-import UI fixture uses the same
launch gate and only local view state. Normal launch still constructs and connects
recording synchronously before any scene, including a background relaunch.

## Map orientation

Turning the phone changes the direction pointer around MapKit's native blue dot,
without rotating the map. The recenter button always requests location-follow mode;
repeated taps cannot enter heading-follow mode. From farther out than a neighborhood
(about 1.5 km across) it zooms in to that scale first; closer zooms are kept. An eye button
beside it hides or shows the blue dot and its pointer without affecting recording or recenter. Manual rotation remains available,
and the adaptive compass returns the map to north-up. The recenter arrow is outlined
when not following and filled when following, with the same state exposed to VoiceOver.
The map observes scene geometry to update heading orientation even for a direct
landscape-left/right flip that does not change its size.

Boost Visited Areas starts enabled on new installs and on the first launch after
updating from an earlier build. Changes made in Settings after that persist. When
enabled, visited cells keep an 8 pt minimum radius, so they stay visible even
when the map shows a whole continent. With boost off, the minimum is 3 pt.
Original's holes fade toward that edge. Street-level views are unchanged.

`HeadingMapView` owns a heading-only Core Location manager, separate from exploration.
It runs only while the map has a window, the scene is active, location permission
and heading hardware are available, and `LocationService.usesMapLocation` is true.
Backgrounding, removing the map or selecting Study OFF/automatic pause-resume stops
heading updates and clears the pointer. Invalid readings hide the pointer; magnetic
heading is used when true heading is unavailable. Each callback captures the current
session ID before the main-actor hop: callbacks queued before a stop/restart are
ignored, while the first cached reading in the new session is accepted. This manager
never requests location samples or changes recording.

While the app is in the background the map turns off MapKit's user location and stops
rebuilding the fog snapshot; both resume when the app returns. Only `LocationService`
requests locations then.

## Location and correctness constraints

Exploration is based on actual location samples. The application never invents a
route between sparse samples. Standard location updates prioritize continuity:
background updates stay enabled, automatic pausing remains disabled, and
significant-change monitoring remains a recovery/relaunch safety net rather than
the primary tracker. The Study-only feasibility proposal is documented in
[Automatic stationary pause and walking resume](proposals/2026-10-15-automatic-stationary-pause-and-resume.md).
It evaluates framework-managed stationary/resume behavior without changing the
production default. The earlier measurement-first study is historical. Proving
a battery-saving percentage is not a prerequisite for this feasibility answer.
The earlier explored-area adaptive-location proposal is deprecated.

The isolated Study app can select a persisted `CLLocationUpdate.liveUpdates(.fitness)`
source. `LocationService` retains its background and Always service sessions,
keeps the sequence open while the framework suspends updates for a stationary
user, and cancels old generations when sources or permissions change. This arm
disables location requests from the legacy manager and MapKit user location,
including the native dot and follow mode. Both identities record through the
same app-owned `ExplorationRecorder`, wired before the map is created. Missing or unknown selections keep legacy behavior.

Normal Fog offers the same source as **Pause When Still** in Settings, on by default, so
ordinary use can show whether iOS pauses while the phone is still and catches the start
of the next walk. With it on, the blue dot and follow stay available, significant-change
monitoring keeps running as a relaunch safety net, and legacy tracking takes over whenever
the live source cannot run or appears to have missed a walk, until the phone has stayed put
for five minutes or the app next returns to the foreground. Settings lists the past week's
missed walks with a straight-line minimum distance for each. It also shows when the current pause began
and how long tracking has been paused in the past hour, the past 24 hours and the past 7 days.
In the background, sustained slow movement near the last rest, or waiting there for a
location, switches to hundred-metre positioning for up to five minutes at a time. Signs of
departure bring back live updates, and full-accuracy checks between stretches let automatic
pause resume. Settings shows
lower-accuracy time separately from the full-accuracy request estimate.
Below that it splits the past 24 hours, and again the past 7 days, of regular tracking into time spent within 100 m of where the phone last rested,
travelling at walking pace, travelling faster, and waiting for a location. Settings shows the
switch and these details only in admin mode; without it the switch stays on. Whether this saves battery is
not measured. See the
[prototype record](evidence/automatic-pause-resume-prototype.md) for the focused
trial and evidence limits.

## Operational constraints

- The grid coordinate system is globally aligned at `(0°, 0°)` and uses a 50 m
  cell size for all new visits.
- Core Data model changes must be lightweight-migratable. An unreadable store
  (corrupt, or a model change migration can't open) is copied aside (including its WAL
  and SHM) before being recreated empty, and the user is told. Other load errors may be
  transient, so that store is left untouched. Generic migration errors require a definitive
  unreadable cause; unknown or mixed causes preserve storage. That case and any backup or
  reset failure disable writes for that launch; originals are never deleted as a fallback. The UI
  reports unavailable storage.
- XCTest is the test framework. Tests for main-actor observable stores use the
  repository's established async pattern to avoid an iOS simulator deallocation
  crash.
- The Xcode project has no shared scheme. Build and test commands in `AGENTS.md`
  therefore rely on the local autogenerated `FogOfWalk` scheme.

For implementation detail, read the [codebase guide](CODEBASE.md). For
constraints, build commands, and agent behavior, read the repository's `AGENTS.md`.

Discovery statistics ignore missing dates when selecting the first walk. Locality map
centers and spans unwrap longitude across the largest empty gap, keeping date-line
localities compact rather than centering them near Greenwich.
