# DeskNotes

A macOS app that turns your desk into a drawing surface using the **Desk View** camera
(built-in on recent MacBooks, or an iPhone via Continuity Camera).

- **Pen on the desk** → ink on the canvas. The app tracks the pen tip and only draws while the tip
  is pressed against the desk.
- **One finger** → pan the canvas.
- **Two fingers** → pinch to zoom.

## Build & run

```sh
./scripts/bundle.sh          # builds dist/DeskNotes.app (release)
open dist/DeskNotes.app      # grant camera access on first launch
```

Dev loop: `swift run DeskNotesApp` (camera permission is inherited from your terminal).

Checks: `./scripts/check.sh` (swift-format lint + build + tests).

## Requirements

macOS 14+, a Desk View camera (MacBook with Center Stage 12MP camera, or iPhone 11+ via Continuity Camera).
