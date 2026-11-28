import DeskNotesCore
import SwiftUI

/// Debug overlay drawn over the camera preview: hand landmarks by role, pen tip + axis, the hover-filtered tip,
/// a contact probability bar with the thresholds, and FPS / latency / engine time.
struct DebugOverlayView: View {
    let snapshot: TrackingSnapshot
    let mapping: any DeskMapping
    let contact: ContactSettings

    /// Pen-axis length drawn from the tip, in analysis pixels.
    private static let axisLengthPixels = 70.0

    var body: some View {
        ZStack(alignment: .topLeading) {
            Canvas { ctx, size in
                drawHands(&ctx, size: size)
                drawTip(&ctx, size: size)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(
                    String(
                        format: "cam %.1f · track %.1f fps · %.0f ms lag", snapshot.cameraFPS, snapshot.fps,
                        snapshot.latencyMs))
                Text(String(format: "engine %.2f ms", snapshot.output.timings["total"] ?? 0))
            }
            .font(.system(size: 9, design: .monospaced))
            .foregroundStyle(.white)
            .padding(4)
            .background(.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 4))
            .padding(6)
            contactBar
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                .padding(6)
        }
    }

    // MARK: Hands

    /// Bone segments: wrist to each finger base, along each finger, and across the knuckles.
    static let bones: [(HandJoint, HandJoint)] = {
        var b: [(HandJoint, HandJoint)] = []
        for finger in Finger.allCases {
            let j = finger.joints
            b.append((.wrist, j[0]))
            for k in 1..<j.count { b.append((j[k - 1], j[k])) }
        }
        b += [(.indexMCP, .middleMCP), (.middleMCP, .ringMCP), (.ringMCP, .littleMCP)]
        return b
    }()

    /// Overlay color for a hand role.
    static func color(for role: HandRole?) -> Color {
        switch role {
        case .penGrip: .orange
        case .pointing(let fingers): fingers.count >= 2 ? .green : .cyan
        case .idle, nil: .gray
        }
    }

    /// Short label for a hand role.
    static func label(for role: HandRole?) -> String {
        switch role {
        case .penGrip: "pen"
        case .pointing(let fingers): "point ×\(fingers.count)"
        case .idle, nil: "idle"
        }
    }

    private func view(_ p: Vec2, _ size: CGSize) -> CGPoint {
        CGPoint(x: p.x * Double(size.width), y: p.y * Double(size.height))
    }

    private func drawHands(_ ctx: inout GraphicsContext, size: CGSize) {
        for (i, hand) in snapshot.hands.enumerated() {
            let role = i < snapshot.output.roles.count ? snapshot.output.roles[i] : nil
            let color = Self.color(for: role)
            var bones = Path()
            for (a, b) in Self.bones {
                guard let pa = hand.point(a), let pb = hand.point(b) else { continue }
                bones.move(to: view(pa, size))
                bones.addLine(to: view(pb, size))
            }
            ctx.stroke(bones, with: .color(color.opacity(0.8)), lineWidth: 1.5)
            for joint in HandJoint.allCases {
                guard let p = hand.point(joint) else { continue }
                let v = view(p, size)
                let r: CGFloat = joint == .wrist ? 3 : 2
                ctx.fill(
                    Path(ellipseIn: CGRect(x: v.x - r, y: v.y - r, width: 2 * r, height: 2 * r)), with: .color(color))
            }
            if let wrist = hand.point(.wrist) {
                let v = view(wrist, size)
                ctx.draw(
                    Text(Self.label(for: role)).font(.system(size: 9, weight: .semibold)).foregroundColor(color),
                    at: CGPoint(x: v.x, y: v.y + 10))
            }
        }
    }

    // MARK: Tip

    private func drawTip(_ ctx: inout GraphicsContext, size: CGSize) {
        if let tip = snapshot.output.tip {
            let v = view(tip.position, size)
            let color: Color =
                switch tip.source {
                case .imageTrace: .green
                case .colorMarker: .pink
                case .gripExtrapolation: .yellow
                }
            if let axis = tip.axis, snapshot.imageSize.x > 0 {
                // Axis is a pixel-space unit vector; the preview keeps the image aspect, so one scale fits both axes.
                let k = Double(size.width) / snapshot.imageSize.x * Self.axisLengthPixels
                var line = Path()
                line.move(to: v)
                line.addLine(to: CGPoint(x: v.x + axis.x * k, y: v.y + axis.y * k))
                ctx.stroke(line, with: .color(color.opacity(0.8)), style: StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
            }
            let r = 4.0 + 4.0 * tip.confidence
            let circle = Path(ellipseIn: CGRect(x: v.x - r, y: v.y - r, width: 2 * r, height: 2 * r))
            if snapshot.output.contact.isDown {
                ctx.fill(circle, with: .color(color))
            } else {
                ctx.stroke(circle, with: .color(color), lineWidth: 2)
            }
        }
        if let desk = snapshot.output.smoothedTipDesk {
            let v = view(mapping.imagePoint(fromDesk: desk), size)
            var cross = Path()
            cross.move(to: CGPoint(x: v.x - 6, y: v.y))
            cross.addLine(to: CGPoint(x: v.x + 6, y: v.y))
            cross.move(to: CGPoint(x: v.x, y: v.y - 6))
            cross.addLine(to: CGPoint(x: v.x, y: v.y + 6))
            ctx.stroke(cross, with: .color(.white), lineWidth: 1)
        }
    }

    // MARK: Contact

    private var contactBar: some View {
        let c = snapshot.output.contact
        return HStack(spacing: 6) {
            Text(c.isDown ? "DOWN" : "up")
                .font(.system(size: 9, weight: .bold, design: .monospaced))
                .foregroundStyle(c.isDown ? .green : .white)
                .frame(width: 30, alignment: .leading)
            GeometryReader { geo in
                let w = geo.size.width
                ZStack(alignment: .leading) {
                    Rectangle().fill(.white.opacity(0.2))
                    Rectangle().fill(c.isDown ? Color.green : Color.white.opacity(0.8))
                        .frame(width: w * min(max(c.probability, 0), 1))
                    Rectangle().fill(.red).frame(width: 1).offset(x: w * contact.downThreshold)
                    Rectangle().fill(.yellow).frame(width: 1).offset(x: w * contact.upThreshold)
                }
            }
            .frame(height: 6)
            Text(String(format: "%.2f", c.probability))
                .font(.system(size: 9, design: .monospaced))
                .foregroundStyle(.white)
        }
        .padding(4)
        .background(.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 4))
    }
}

/// Numeric readout under the preview: every contact signal, per-stage timings, tip and roles.
struct DebugStatsView: View {
    @ObservedObject var tracking: TrackingState

    private static let stages = ["roles", "tip", "contact", "ink", "gestures", "total"]

    var body: some View {
        if let s = tracking.snapshot {
            VStack(alignment: .leading, spacing: 3) {
                row("camera fps", String(format: "%.1f", s.cameraFPS))
                row("tracking fps", String(format: "%.1f", s.fps))
                row("latency", String(format: "%.0f ms", s.latencyMs))
                row(
                    "roles",
                    s.output.roles.isEmpty
                        ? "–" : s.output.roles.map { DebugOverlayView.label(for: $0) }.joined(separator: ", "))
                if let tip = s.output.tip {
                    row("tip", String(format: "%@ %.2f", tip.source.rawValue, tip.confidence))
                } else {
                    row("tip", "–")
                }
                row(
                    "contact",
                    String(format: "%.2f %@", s.output.contact.probability, s.output.contact.isDown ? "down" : "up"))
                ForEach(s.output.contact.signals.keys.sorted(), id: \.self) { key in
                    row("  " + key, String(format: "%.3f", s.output.contact.signals[key] ?? 0))
                }
                Divider()
                ForEach(Self.stages, id: \.self) { stage in
                    row(stage, String(format: "%.2f ms", s.output.timings[stage] ?? 0))
                }
            }
            .font(.system(size: 10, design: .monospaced))
        } else {
            Text("No tracking data").font(.caption).foregroundStyle(.secondary)
        }
    }

    private func row(_ name: String, _ value: String) -> some View {
        HStack {
            Text(name).foregroundStyle(.secondary)
            Spacer()
            Text(value)
        }
    }
}
