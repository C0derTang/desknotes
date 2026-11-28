# CLAUDE.md — DeskNotes

macOS app that maps the **Desk View** camera onto a drawing canvas. A pen whose tip is pressed on the
desk draws; one finger pans; two fingers pinch-zoom. Native Swift (SwiftPM), SwiftUI, AVFoundation, Vision.

## Commands

| What | Command |
| --- | --- |
| Full gate (lint + build + test) — must pass before every PR | `./scripts/check.sh` |
| Build | `swift build` |
| Tests | `swift test` (filter: `swift test --filter HomographyTests`) |
| Format (auto-fix) | `swift format format -i -r Sources Tests Package.swift` |
| Run app (dev) | `swift run DeskNotesApp` (inherits the terminal's camera permission) |
| Build .app bundle | `./scripts/bundle.sh` then `open dist/DeskNotes.app` |
| Offline replay / eval | `swift run desknotes-replay <recording-dir or synthetic>` |

Toolchain: Swift 6.x (Xcode 26+), macOS 14+ deployment target. No third-party dependencies — keep it that way
unless an issue explicitly says otherwise.

## Module map

| Target | Role | May import |
| --- | --- | --- |
| `DeskNotesCore` | Pure, deterministic logic: contracts, geometry/homography, filters, image analysis (pen tip, contact), hand-role + gesture recognition, canvas document/viewport, `TrackingEngine` | Foundation, CoreGraphics, simd **only** |
| `DeskNotesCapture` | AVFoundation Desk View capture, Vision hand pose → `HandObservation`, pixel-buffer → `BGRAImage`, paper/rectangle detection, recording frames to disk | Core + Apple media frameworks |
| `DeskNotesTestSupport` | Synthetic desk scenes (desk texture, hand landmarks, pen with height + shadow, ink) for tests and replay | Core |
| `DeskNotesApp` | SwiftUI app: canvas view, camera preview + debug overlay, calibration, toolbar, settings | everything |
| `desknotes-replay` | CLI: run the pipeline on recordings or synthetic scenes, print metrics | everything |

### Contract files (shared interfaces — do not change unless the issue is about them)

- `Sources/DeskNotesCore/Contracts/` — `Geometry.swift` (Vec2, DeskMapping), `Hand.swift` (HandObservation,
  joints), `Images.swift` (LumaImage, BGRAImage), `Pipeline.swift` (FrameInput, HandRole, PenTipEstimate,
  ContactEstimate, InkEvent, NavigationEvent and the `*ing` protocols).
- `Package.swift`, `scripts/`, `.github/workflows/`, `Resources/Info.plist`.

Need a contract change? Stop and flag it to master in the PR notes instead of editing.

## Coordinate conventions (load-bearing — most tracking bugs are here)

- **Image space**: normalized camera frame, origin **top-left**, x right, y down, [0,1]². Vision returns
  **bottom-left** origin — `DeskNotesCapture` flips `y → 1 - y` before anything reaches Core.
- **Pixel space**: image space × analysis image size. Do every distance/angle/threshold in pixel space (the
  frame is 4:3, so normalized x/y are not isotropic). Express thresholds relative to hand size where possible
  so they are resolution-independent.
- **Desk space**: `DeskMapping` output, normalized calibrated region, origin top-left.
- **Canvas space**: document points. `Viewport` maps canvas ↔ view.
- Desk View frames arrive already rectified (top-down, the user's side of the desk at the **bottom** of the
  frame, the laptop at the top). Do not add your own rotation unless a setting asks for it.
- Camera is 1920×1440 @ 30 fps; analysis runs on a downsampled 960×720 copy.

## Tracking design notes

- Pen tip: trace the pen body outward from the thumb/index pinch in the image; fall back to landmark
  extrapolation; optional color-marker mode for maximum accuracy.
- Pen down ("writing") is monocular and therefore heuristic. It is a **fused score with hysteresis**, from
  signals like tip-to-shadow gap, new ink appearing behind the tip, hand apparent scale vs a calibrated
  desk-level baseline, and tip motion. Every signal must appear in `ContactEstimate.signals` so the debug
  overlay and replay tool can show it.
- Inking must never flicker: debounce down/up, smooth points (One Euro filter), and suppress navigation
  gestures while a pen-grip hand is present.

## Code conventions

- Swift 6 language mode for Core/TestSupport (strict concurrency); Capture/App/CLI use Swift 5 mode because of
  AVFoundation delegate APIs. Value types and `mutating` state machines in Core; no singletons, no global state.
- Core is synchronous and deterministic: same frames in → same events out. Time comes from
  `FrameInput.timestamp`, never `Date()`.
- Performance budget: full per-frame Core pipeline < 8 ms at 960×720 on Apple silicon (release). Avoid
  per-pixel allocation; scan only regions of interest around the hand.
- Public API gets a one-line doc comment. No commented-out code. Formatting = `swift format` with the repo
  `.swift-format` (120 cols, 4 spaces).
- Tests use **Swift Testing** (`import Testing`, `@Suite`, `@Test`, `#expect`). Put them in
  `Tests/<Target>Tests/<Name>Tests.swift`. Tests that need camera hardware or permission must be skipped when
  unavailable (never fail CI because there is no camera).
- CI runs an older Swift than local Xcode: keep `#expect(...)` expressions simple — hoist mixed-literal arithmetic
  (`10 + 2.0 / 30`) into typed locals, or the CI type-checker times out.
- Image-analysis code must be tested against `DeskNotesTestSupport` synthetic scenes with explicit accuracy
  thresholds (e.g. tip error < 4 px at 960×720), not just "does not crash".

## Git / PR conventions

- Branches: `main` (human-promoted releases), `development` (integration; PR target). Feature branches
  `issue/<n>-<slug>` off `development`.
- Commits: `<type>: <description>` (feat/fix/refactor/chore/docs/test/perf).
- PR title: `<type>: <description> (#<issue>)`; body starts with `Closes #<n>`.
- `.worktrees/` is gitignored and used for isolated builder worktrees.
