# DeskNotes

A macOS app that turns your desk into a drawing surface using the **Desk View** camera
(built-in on recent MacBooks, or an iPhone via Continuity Camera).

- **Pen on the desk** → ink on the canvas. The app tracks the pen tip and only draws while the tip
  is pressed against the desk.
- **One finger** → pan the canvas.
- **Two fingers** → pinch to zoom.

## Requirements

- macOS 14 or later.
- A Desk View camera: a MacBook with the Center Stage 12MP camera, or an iPhone 11 or later used as a
  Continuity Camera.
- A pen (or a pen-like object) to draw with. A colored band near the tip improves accuracy; see
  [Pen tip detection](#pen-tip-detection).

## Build & run

```sh
./scripts/bundle.sh          # builds dist/DeskNotes.app (release)
open dist/DeskNotes.app      # grant camera access on first launch
```

Dev loop: `swift run DeskNotesApp` (camera permission is inherited from your terminal).

Checks: `./scripts/check.sh` (swift-format lint + build + tests).

### First launch

macOS asks for camera access the first time the app starts capture. If you deny it, allow DeskNotes in
**System Settings › Privacy & Security › Camera**. The Inspector shows a button that opens that pane.

## Quick start

1. Put the camera so it looks down at the desk, with you on the bottom of the frame and the laptop at the top.
2. Open the Inspector (sidebar icon in the toolbar) and check that **Tracking** appears under the camera status.
3. Calibrate the desk area (see [Calibration](#calibration)).
4. Pick a pen color and width in the toolbar, then write on the desk.

## Drawing and navigation

| Input | Action |
| --- | --- |
| Pen tip pressed on the desk | Draw ink |
| One finger on the desk | Pan the canvas |
| Two fingers on the desk | Pinch to zoom |
| Mouse or trackpad on the canvas | Draw (fallback input) |

Toolbar controls:

- **Colors**: Black, Blue, Red, Green (the three-dot palette).
- **Pen width**: slider, 1–12 pt.
- **Undo / Redo**, **Clear** (removes all strokes).
- **Fit to Content**: zoom and pan so every stroke is visible.
- **Export**: PNG or SVG of the drawing.
- **Record**: records camera frames for offline replay (see [Recording for bug reports](#recording-for-bug-reports)).
- **Debug Overlay**: draws tracking data on the camera preview.
- **Inspector**: shows or hides the settings sidebar.

## Calibration

The app needs to know which part of the camera image is the desk. Use the controls in the Inspector's
**Calibration** section:

- **Detect Paper**: finds a sheet of paper in the camera image and uses its corners as the desk area.
  Put a sheet of paper fully inside the frame first. If no paper is found, the message says so and you
  can drag the corners instead.
- **Edit corners on preview**: turns on draggable corner handles over the camera preview. Drag each corner
  to the desk edges. Corners must form a convex quadrilateral; otherwise the change is rejected.
- **Whole Frame**: uses the entire camera image as the desk. Good for a quick test, but less accurate if
  the desk is not filling the frame.
- **Rotate**: turns the desk 90° clockwise per press, if the camera is mounted sideways or upside down.
- **Mirror**: flips the desk left-right, if the camera image is reversed.

The label under the buttons says whether the desk is the **calibrated quad** or the **whole camera frame**.
Calibration is saved and reused the next time you launch the app.

Tip: calibrate to the paper you actually draw on, not to the whole frame. If your hands rest on the
palm rest or keyboard area in the image, the palm rest can be mistaken for the desk. Calibrating to the
paper (Detect Paper, or drag the corners to the paper's edges) keeps the drawing area limited to where
you write.

## Pen down (when ink starts and stops)

The Inspector's **Pen Down** section decides when the pen is "down" and drawing:

| Mode | How it works | Use it when |
| --- | --- | --- |
| **Auto** (default) | The app estimates pen-down from the camera: the tip's distance to its shadow, new ink appearing under the tip, hand size, and tip motion. Thresholds are tunable under **Contact Thresholds**. | Normal drawing. Try this first. |
| **While gripping** | Pen down while a pen-grip hand (thumb and index finger together, holding the pen) is on the desk with its tip visible. | Auto misses strokes or inks when you do not want it to, and your grip is consistent. |
| **Hold Space** | Ink only while you hold the Space key. Releasing Space always lifts the pen. Space in a text field types a space as usual. | Testing, or when you want an explicit switch. |

**Contact Thresholds** (Down, Up, Frames to down, Frames to up) tune Auto mode. Raise **Down** if the pen
inks when it should not; lower it if the pen misses strokes. Raise the frame counts to reduce flicker
(the pen must stay down or up for more frames before the state changes). Every value is clamped to a valid
range, so the up threshold always stays below the down threshold.

## Pen tip detection

Under **Pen Tip → Detection**:

- **Auto** (default): finds the tip by tracing the pen body from your thumb and index finger, with a
  fallback that extrapolates from hand landmarks.
- **Color marker**: tracks a colored band you add to the pen near the tip. Use it when Auto is unreliable,
  for example with a dark or plain pen. Put a band in a distinct color (red works well) that is not
  common on your desk or clothes, close to the tip.
  - Click **Pick from Preview** and then click the band in the camera preview. This needs **Camera
    preview** turned on.
  - **Tolerance** widens or narrows the color match. Start with the default; raise it if the tip is lost
    under changing light, lower it if other objects are picked up.

## Frame rate

Under **Camera → Frame rate**:

- **30 fps (sharper)** (default): fixed 30 frames per second. Less motion blur, so tracking is more
  precise, but the image is darker in dim rooms.
- **Auto (brighter)**: the camera chooses its exposure. In low light it can drop to about 15 fps. Use it
  when the image is too dark to track, accepting less precise tracking.

Changing this setting restarts tracking and ends any stroke in progress.

## Recording for bug reports

If tracking misbehaves, record a short clip and send it with your report:

1. Click **Record** in the toolbar (or **Record Frames** in the Inspector) and reproduce the problem for
   a few seconds. Click **Stop Recording** when done.
2. The Inspector shows the folder where the frames were saved, under
   `~/Library/Application Support/DeskNotes/Recordings/<timestamp>/`.
3. To replay the recording offline from a checkout of this repo, run:

   ```sh
   swift run desknotes-replay recording <dir>
   ```

   Add `--json` for machine-readable metrics, or `--dump-overlay <outdir> --every K` to save annotated
   frames. `--labels labels.json` adds pen-down intervals for scoring.

Other replay commands (for developers):

```sh
swift run desknotes-replay synthetic --scenario all   # synthetic scenes, no camera needed
swift run desknotes-replay live --seconds 10 [--camera <name>] [--calibration <json>]
```

`live` runs the pipeline on the camera for a fixed time and prints metrics. Run
`swift run desknotes-replay` with no arguments for full usage.

## Troubleshooting

| Symptom | What to do |
| --- | --- |
| **Dim light**: the image is dark, tracking is weak, or strokes are missed | Add light on the desk. Or switch **Frame rate** to **Auto (brighter)**, which trades sharpness for brightness. |
| **Palm rest or hands are mistaken for the desk**, or strokes appear where you are not writing | Calibrate to the paper: **Detect Paper**, or **Edit corners on preview** and drag to the paper's edges. Avoid **Whole Frame** in that case. |
| **Pen inks when it should not** | Use **While gripping** or raise **Down** under Contact Thresholds. |
| **Pen does not ink, or strokes break up** | Try **While gripping**, lower **Down**, or switch Pen Tip to **Color marker** with a colored band near the tip. |
| **Tip jumps to the wrong place** | Recalibrate, or use a color marker. Check that the camera is looking straight down. |
| **Camera not found** | Check the **Device** picker, press **Refresh Devices**, and confirm the MacBook camera or iPhone Continuity Camera is connected. |
| **Camera is in use by another app** (FaceTime, Zoom, Photo Booth, and others) or the status says **Camera interrupted** | Quit the other app, then click **Retry** in the Inspector. |
| **Camera disconnected** | Reconnect it, then click **Retry**, or pick another device. The app does not restart on its own after a disconnect. |
| **Camera access is denied** | Allow DeskNotes in **System Settings › Privacy & Security › Camera**, then click **Retry** or restart the app. |
| **Nothing is drawn after launch** | Confirm the camera status reads **Tracking**, the desk is calibrated, and the pen tip is inside the desk area. |

If a problem persists, attach a recording (see above) and the app version to your issue.
