# Fog of Walk documentation

This directory contains durable, product-local documentation for Fog of Walk.
Runtime code, tests, and configuration remain authoritative for current behavior.
The workspace initiative tracker records only current lifecycle, milestones,
blockers, and next actions; it does not replace these product documents.

## Start here

- [`AGENTS.md`](../AGENTS.md) at the repository root holds the working rules
  for contributors and coding agents: constraints, test conventions, build
  commands and the feature checklist. The [codebase guide](CODEBASE.md) is its
  implementation reference: layout, data flow, rendering, landmarks, backup and
  test helpers. [`SETUP.md`](../SETUP.md) covers project wiring, the Study
  app build, and regenerating the landmark database.
- [System architecture](SYSTEM.md) describes the enduring application structure,
  data ownership, and operational constraints.
- [Automatic stationary pause and walking resume](proposals/2026-10-15-automatic-stationary-pause-and-resume.md)
  is the owner-directed feasibility plan: build the smallest Study-only prototype
  and answer whether stationary tracking can pause and walking resumes automatically
  with the screen locked. Start with one focused idle-to-walk trial after software
  verification. Extensive battery-comparison trials are outside this delivery.
  The [Study prototype and focused trial](evidence/automatic-pause-resume-prototype.md)
  records its supported source design, software evidence and phone procedure. The focused
  trial was replaced by a Pause When Still switch in the normal app, now on by default, judged
  by ordinary use.
- [Location Energy and Reliable Resume](proposals/2026-10-09-location-energy-and-reliability.md)
  retains the earlier measurement-first study. Its measurement prerequisites and
  repetition matrix are superseded for current work. The original
  [Adaptive Location Tracking plan](proposals/2026-09-04-adaptive-location-tracking.md)
  remains deprecated. Lifecycle and next actions live in the workspace's Automatic
  Stationary Pause and Walking Resume initiative.
- [Landmark map responsiveness: investigation and options](proposals/2026-10-28-landmark-map-responsiveness.md)
  preserves the rationale for the native MapKit annotations merged in
  [PR #11](https://github.com/JBraff/FogOfWalk/pull/11). Normal-app Release build 18
  passed the physical gesture checks.
  See the [implementation, delivery and acceptance verification](evidence/native-landmark-annotations.md)
  for the 318-test result and technical acceptance findings. The [original simulator probe record](evidence/landmark-rendering-investigation.md)
  preserves reproducible touch-routing and redraw-order evidence.
- [Navigation and Explore — simple plan](proposals/2026-10-22-navigation-explore-plan.md)
  is the owner-directed plan for map orientation, a fog peek, nearby undiscovered
  landmarks and an optional route preview. It deliberately leaves turn-by-turn
  navigation to Apple Maps. It is separate from the location-tracking work above.
  The [original product brief](proposals/2026-10-22-navigation-explore-original.md)
  is preserved as supplied. Lifecycle lives in the workspace
  `fog-walking-companion` initiative.

## Documentation areas

- `proposals/` holds product designs that are under consideration and have not
  yet become accepted architecture.
- `history/plans/` and `history/designs/` preserve completed or superseded
  implementation planning artifacts without presenting them as current work.
- `decisions/` will contain accepted, durable architectural decisions when a
  decision needs its own rationale and alternatives.
- `evidence/` contains public technical findings, methods, software verification
  and explicit limits supporting a product decision or release outcome. Keep
  personal trial narratives, participant measurements, raw traces, device
  inventories and connection/setup history private. This applies even when
  coordinates and identifiers have been removed; use synthetic examples instead.

Historical location-energy study records include the
[baseline protocol](evidence/location-energy-baseline-protocol.md) and
[diagnostics and instrumentation findings](evidence/location-energy-diagnostics-verification.md).
The [departure reference qualification procedure](evidence/location-energy-reference-qualification.md)
defines independent timing and measured-distance evidence requirements.
The [analysis readiness record](evidence/location-energy-analysis-readiness.md)
documents offline trace-export checks and remaining preflight work.
The [attribution preparation draft](evidence/location-energy-attribution-preparation.md)
records current measurement limits and the checks needed before another comparison.
The [locked-screen readiness procedure](evidence/location-energy-locked-screen-readiness.md)
prepares the next bounded stationary check, including concrete Xcode disconnection
and separate sleep/consumer-attribution decisions.
The [stationary tracking-control protocol](evidence/location-energy-tracking-control-protocol.md)
prepares Study build 4's all-consumer OFF control and the subsequent matched
comparison. Its first phone check qualifies the newly disabled consumers and
sleep instrumentation before any long pair.
These records retain technical conclusions and evidence limits; they do not establish
automatic pause/resume or battery savings. Their old next-test instructions do not
override the current focused feasibility plan.
