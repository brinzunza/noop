import SwiftUI
import StrandDesign
import StrandAnalytics

// MotionLabView.swift — "Motion Lab": watch the strap's raw movement live, and let it count your sets.
//
// Streams the strap's raw 100 Hz 6-axis IMU (accelerometer + gyroscope) and shows
//   • live scrolling graphs of the last 10 s of accelerometer and gyroscope,
//   • the 1-D "rep signal" the counter is following, with its rep band and rep marks,
//   • the detected exercise, set number and rep count, a rest timer, and a list of finished sets that
//     you can name (naming TEACHES the recogniser — see `ExerciseRecognizer`).
//
// The data path and detection live in `LiveMotionStream` / `RepSetEngine`; this file is presentation only.
// `MotionLabView` is the thin environment wrapper; `MotionLabContent` takes the stream and two closures so
// it has no dependency on the BLE manager.

struct MotionLabView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var live: LiveState

    var body: some View {
        ScreenScaffold(
            title: "Motion Lab",
            subtitle: "Live strap motion, rep counting and exercise detection."
        ) {
            MotionLabContent(
                stream: model.ble.motion,
                connected: live.connected,
                start: { model.ble.startLiveMotion() },
                stop: { Task { await model.ble.stopLiveMotion() } }
            )
        }
    }
}

struct MotionLabContent: View {
    @ObservedObject var stream: LiveMotionStream
    let connected: Bool
    /// Returns false if the stream could not start (not connected / another raw capture is running).
    let start: () -> Bool
    let stop: () -> Void

    @State private var startFailed = false
    @State private var naming: DetectedSet?
    @State private var customName = ""
    @State private var confirmClear = false

    var body: some View {
        VStack(alignment: .leading, spacing: NoopMetrics.sectionSpacing) {
            controlCard
            if stream.isStreaming || stream.packets > 0 {
                liveCard
                graphsCard
            }
            if !stream.sets.isEmpty { setsCard }
            aboutCard
        }
        .onChangeCompat(of: connected) { isUp in
            if !isUp { stream.noteLinkLost() }
        }
        .alert("Name this set", isPresented: Binding(get: { naming != nil }, set: { if !$0 { naming = nil } })) {
            TextField("Exercise", text: $customName)
            Button("Save") {
                if let s = naming { stream.nameSet(s.id, as: customName) }
                naming = nil
            }
            Button("Cancel", role: .cancel) { naming = nil }
        } message: {
            Text("The next set that moves like this one will be recognised by this name.")
        }
        .confirmationDialog("Clear this session?", isPresented: $confirmClear, titleVisibility: .visible) {
            Button("Clear sets and graphs", role: .destructive) { stream.reset() }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text("Exercises you have taught are kept.")
        }
    }

    // MARK: Controls

    private var controlCard: some View {
        StrandCard {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .firstTextBaseline) {
                    Text(stream.isStreaming ? "Streaming" : "Motion stream")
                        .font(StrandFont.headline)
                        .foregroundColor(StrandPalette.textPrimary)
                    Spacer()
                    if stream.isStreaming {
                        Circle().fill(Color.green).frame(width: 8, height: 8)
                    }
                }
                if stream.isStreaming {
                    PacketWatchdog(stream: stream)
                } else if !connected {
                    Text("Connect your strap to start. Motion Lab streams raw movement from the strap, which uses more battery than normal use.")
                        .font(StrandFont.footnote).foregroundColor(StrandPalette.textSecondary)
                } else {
                    Text("Wear the strap on your wrist (or forearm, the same way each time), tap Start, then train. It stops by itself after 90 minutes.")
                        .font(StrandFont.footnote).foregroundColor(StrandPalette.textSecondary)
                }
                if startFailed {
                    Text("Couldn't start. Make sure the strap is connected and that no raw-data capture is running.")
                        .font(StrandFont.footnote).foregroundColor(.orange)
                }
                HStack(spacing: 10) {
                    if stream.isStreaming {
                        Button(role: .destructive) { stop() } label: {
                            Label("Stop", systemImage: "stop.fill").frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent).tint(.red)
                    } else {
                        Button {
                            startFailed = !start()
                        } label: {
                            Label("Start", systemImage: "play.fill").frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(!connected)
                    }
                    if !stream.sets.isEmpty || stream.packets > 0 {
                        Button("Clear") { confirmClear = true }.buttonStyle(.bordered)
                    }
                }
            }
        }
    }

    // MARK: Live readout

    private var liveCard: some View {
        StrandCard(tint: stream.engine.phase == .counting ? StrandPalette.accent : nil) {
            VStack(alignment: .leading, spacing: 6) {
                Text(headline)
                    .font(StrandFont.title2)
                    .foregroundColor(StrandPalette.textPrimary)
                    .lineLimit(2)
                    .minimumScaleFactor(0.7)
                if stream.engine.phase == .counting {
                    HStack(alignment: .firstTextBaseline, spacing: 14) {
                        Text("\(stream.engine.reps)")
                            .font(StrandFont.number(64, weight: .bold))
                            .foregroundColor(StrandPalette.accent)
                            .monospacedDigit()
                        VStack(alignment: .leading, spacing: 2) {
                            Text(stream.engine.reps == 1 ? "rep" : "reps").font(StrandFont.subhead)
                            if let g = stream.engine.guess {
                                Text(setLabel(for: g)).font(StrandFont.caption).foregroundColor(StrandPalette.textSecondary)
                            }
                            if let p = stream.engine.periodS {
                                Text(String(format: "%.1f s per rep", p)).font(StrandFont.caption)
                                    .foregroundColor(StrandPalette.textSecondary)
                            }
                        }
                        .foregroundColor(StrandPalette.textPrimary)
                    }
                } else if let sub = idleSubtitle {
                    Text(sub).font(StrandFont.footnote).foregroundColor(StrandPalette.textSecondary)
                }
            }
        }
    }

    private var headline: String {
        switch stream.engine.phase {
        case .counting:
            return stream.engine.guess?.name ?? "Counting…"
        case .cardio:
            return "Cardio rhythm"
        case .idle:
            if stream.engine.lastSetEndS != nil, let last = stream.sets.last {
                return "Last: \(last.exercise)"
            }
            return stream.isStreaming ? "Ready — start your set" : "Stream stopped"
        }
    }

    private var idleSubtitle: String? {
        switch stream.engine.phase {
        case .cardio:
            return "A fast steady rhythm (walking, running, jumping jacks). Lifting sets aren't counted while it lasts."
        case .idle:
            if let end = stream.engine.lastSetEndS {
                let rest = max(0, Int(stream.engineNow - end))
                let last = stream.sets.last.map { "\($0.reps) reps" } ?? ""
                return "Rest \(Self.mmss(rest)) · \(last)"
            }
            return stream.isStreaming ? "Do 3 or more steady reps and the set is picked up automatically." : nil
        case .counting:
            return nil
        }
    }

    private func setLabel(for g: ExerciseGuess) -> String {
        let n = stream.setNumber(for: g.name) + 1
        return g.source == .taught ? "Set \(n) · matched your \(g.name)" : "Set \(n) · movement pattern"
    }

    // MARK: Graphs

    private var graphsCard: some View {
        StrandCard {
            VStack(alignment: .leading, spacing: 16) {
                Text("Last 10 seconds").font(StrandFont.headline).foregroundColor(StrandPalette.textPrimary)
                SeriesChart(
                    title: "Accelerometer", unit: "g", minHalfRange: 1.25, capacity: MotionGraphWindow.capacity,
                    series: [
                        .init(name: "X", values: stream.graph.ax, color: .orange),
                        .init(name: "Y", values: stream.graph.ay, color: .green),
                        .init(name: "Z", values: stream.graph.az, color: .blue),
                    ])
                SeriesChart(
                    title: "Gyroscope", unit: "°/s", minHalfRange: 120, capacity: MotionGraphWindow.capacity,
                    series: [
                        .init(name: "X", values: stream.graph.gx, color: .orange),
                        .init(name: "Y", values: stream.graph.gy, color: .green),
                        .init(name: "Z", values: stream.graph.gz, color: .blue),
                    ])
                RepSignalChart(trace: stream.trace, center: stream.traceCenter, half: stream.traceHalf,
                               marks: stream.repMarks, now: stream.engineNow, window: 10)
            }
        }
    }

    // MARK: Sets

    private var setsCard: some View {
        StrandCard {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text("Session").font(StrandFont.headline).foregroundColor(StrandPalette.textPrimary)
                    Spacer()
                    Text("\(stream.sets.count) sets · \(stream.sets.reduce(0) { $0 + $1.reps }) reps")
                        .font(StrandFont.caption).foregroundColor(StrandPalette.textSecondary)
                }
                ForEach(ExerciseBlock.blocks(from: stream.sets)) { block in
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text(block.name).font(StrandFont.subhead.weight(.semibold))
                                .foregroundColor(StrandPalette.textPrimary)
                            Spacer()
                            Text("\(block.sets.count) \(block.sets.count == 1 ? "set" : "sets") · \(block.totalReps) reps")
                                .font(StrandFont.caption).foregroundColor(StrandPalette.textSecondary)
                        }
                        ForEach(Array(block.sets.enumerated()), id: \.element.id) { i, s in
                            setRow(s, number: i + 1)
                        }
                    }
                    if block.id != ExerciseBlock.blocks(from: stream.sets).last?.id {
                        Divider().overlay(StrandPalette.hairline)
                    }
                }
            }
        }
    }

    private func setRow(_ s: DetectedSet, number: Int) -> some View {
        HStack(spacing: 10) {
            Text("\(number)").font(StrandFont.captionNumber).frame(width: 18)
                .foregroundColor(StrandPalette.textTertiary)
            Text("\(s.reps) reps").font(StrandFont.bodyNumber).foregroundColor(StrandPalette.textPrimary)
            Text(String(format: "%.1f s/rep", s.features.periodS)).font(StrandFont.caption)
                .foregroundColor(StrandPalette.textSecondary)
            Spacer()
            if s.source == .pattern {
                Text("Not named").font(StrandFont.caption).foregroundColor(.orange)
            }
            Menu {
                ForEach(LiveMotionStream.commonExercises, id: \.self) { name in
                    Button(name) { stream.nameSet(s.id, as: name) }
                }
                if !stream.templates.isEmpty {
                    Divider()
                    ForEach(stream.templates.filter { !LiveMotionStream.commonExercises.contains($0.name) }) { t in
                        Button(t.name) { stream.nameSet(s.id, as: t.name) }
                    }
                }
                Divider()
                Button("Other…") { customName = ""; naming = s }
            } label: {
                Label("Name", systemImage: "tag").labelStyle(.iconOnly)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
        }
    }

    // MARK: About

    private var aboutCard: some View {
        StrandCard {
            VStack(alignment: .leading, spacing: 8) {
                Text("How it works").font(StrandFont.headline).foregroundColor(StrandPalette.textPrimary)
                Text("Reps and sets are found from the rhythm of your movement and work for any exercise where the wrist moves in a repeating pattern. Exercises are recognised by comparing a set to the ones you have named, so name a set once (tap the tag) and the next one is labelled automatically. Until then it shows a movement pattern such as an arm arc or a vertical drive.")
                    .font(StrandFont.footnote).foregroundColor(StrandPalette.textSecondary)
                Text("A wrist sensor can't see your whole body, so two exercises that move the wrist the same way can look alike. Streaming continues if you leave this screen. Tap Stop to end it.")
                    .font(StrandFont.footnote).foregroundColor(StrandPalette.textSecondary)
                if !stream.templates.isEmpty {
                    Text("Taught: " + stream.templates.map(\.name).joined(separator: ", "))
                        .font(StrandFont.caption).foregroundColor(StrandPalette.textTertiary)
                    Button("Forget taught exercises") { stream.forgetTaughtExercises() }
                        .buttonStyle(.borderless).font(StrandFont.caption)
                }
            }
        }
    }

    static func mmss(_ seconds: Int) -> String {
        String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
}

// MARK: - Packet watchdog

/// "Receiving 1 packet/s" while data flows; a hint when it doesn't. Re-evaluated every second with the
/// wall clock (the stream itself only updates when a packet arrives).
private struct PacketWatchdog: View {
    @ObservedObject var stream: LiveMotionStream

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { ctx in
            let gap = stream.lastPacketAt.map { ctx.date.timeIntervalSince($0) }
            let since = stream.startedAt.map { ctx.date.timeIntervalSince($0) } ?? 0
            Group {
                if let gap, gap < 4 {
                    Text("Receiving motion data · \(stream.packets) packets")
                        .foregroundColor(StrandPalette.textSecondary)
                } else if stream.packets == 0, since < 8 {
                    Text("Waiting for the first motion packet…").foregroundColor(StrandPalette.textSecondary)
                } else {
                    Text("No motion data for \(Int(gap ?? since)) s. Check the strap is worn and connected; some firmware does not stream raw motion.")
                        .foregroundColor(.orange)
                }
            }
            .font(StrandFont.footnote)
        }
    }
}

// MARK: - Charts

/// Scrolling multi-series line chart over a fixed sample window (right-aligned: the newest sample is at
/// the right edge). Symmetric auto-scale around zero with a floor so rest noise isn't blown up.
private struct SeriesChart: View {
    struct Series: Identifiable {
        var id: String { name }
        let name: String
        let values: [Float]
        let color: Color
    }

    let title: String
    let unit: String
    let minHalfRange: Double
    let capacity: Int
    let series: [Series]

    private var half: Double {
        let peak = series.flatMap { $0.values }.map { abs(Double($0)) }.max() ?? 0
        return max(minHalfRange, peak * 1.1)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Text(title).font(StrandFont.subhead).foregroundColor(StrandPalette.textPrimary)
                Text(unit).font(StrandFont.caption).foregroundColor(StrandPalette.textTertiary)
                Spacer()
                ForEach(series) { s in
                    HStack(spacing: 4) {
                        Circle().fill(s.color).frame(width: 7, height: 7)
                        Text(s.name).font(StrandFont.caption).foregroundColor(StrandPalette.textSecondary)
                    }
                }
            }
            Canvas { ctx, size in
                let h = half
                let midY = size.height / 2
                // zero line and ±half guides
                for frac in [-0.5, 0.0, 0.5] {
                    var p = Path()
                    let y = midY - CGFloat(frac) * size.height
                    p.move(to: CGPoint(x: 0, y: y)); p.addLine(to: CGPoint(x: size.width, y: y))
                    ctx.stroke(p, with: .color(.secondary.opacity(frac == 0 ? 0.45 : 0.18)), lineWidth: 0.5)
                }
                ctx.draw(Text(String(format: "%.1f", h)).font(.system(size: 9)).foregroundColor(.secondary),
                         at: CGPoint(x: 3, y: 2), anchor: .topLeading)
                ctx.draw(Text(String(format: "−%.1f", h)).font(.system(size: 9)).foregroundColor(.secondary),
                         at: CGPoint(x: 3, y: size.height - 2), anchor: .bottomLeading)
                for s in series {
                    let n = s.values.count
                    guard n > 1 else { continue }
                    let step = max(1, n / max(1, Int(size.width)))
                    var path = Path()
                    var first = true
                    var i = 0
                    while i < n {
                        let x = (CGFloat(capacity - n + i) / CGFloat(capacity - 1)) * size.width
                        let y = midY - CGFloat(Double(s.values[i]) / h) * (size.height / 2)
                        if first { path.move(to: CGPoint(x: x, y: y)); first = false }
                        else { path.addLine(to: CGPoint(x: x, y: y)) }
                        i += step
                    }
                    ctx.stroke(path, with: .color(s.color), style: StrokeStyle(lineWidth: 1.3, lineJoin: .round))
                }
            }
            .frame(height: 110)
            .background(RoundedRectangle(cornerRadius: 8).fill(StrandPalette.surfaceInset))
            .clipShape(RoundedRectangle(cornerRadius: 8))
        }
    }
}

/// The rep signal the counter follows: the movement projected on its dominant axis, the ±band the signal
/// must cross to count, and a tick per counted rep.
private struct RepSignalChart: View {
    let trace: [RepTracePoint]
    let center: Double?
    let half: Double?
    let marks: [Double]
    let now: Double
    let window: Double

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Text("Rep signal").font(StrandFont.subhead).foregroundColor(StrandPalette.textPrimary)
                Text("what the counter sees").font(StrandFont.caption).foregroundColor(StrandPalette.textTertiary)
                Spacer()
            }
            Canvas { ctx, size in
                let t0 = now - window
                let pts = trace.filter { $0.t >= t0 }
                guard pts.count > 1 else {
                    ctx.draw(Text("Waiting for a repeating movement…").font(.system(size: 11)).foregroundColor(.secondary),
                             at: CGPoint(x: size.width / 2, y: size.height / 2), anchor: .center)
                    return
                }
                let lo = pts.map(\.v).min()!, hi = pts.map(\.v).max()!
                let pad = max(0.05, (hi - lo) * 0.12)
                let ymin = lo - pad, ymax = hi + pad
                func x(_ t: Double) -> CGFloat { CGFloat((t - t0) / window) * size.width }
                func y(_ v: Double) -> CGFloat { size.height - CGFloat((v - ymin) / (ymax - ymin)) * size.height }
                if let c = center, let h = half {
                    for (level, alpha) in [(c + 0.3 * h, 0.5), (c - 0.3 * h, 0.5), (c, 0.2)] {
                        var p = Path()
                        p.move(to: CGPoint(x: 0, y: y(level))); p.addLine(to: CGPoint(x: size.width, y: y(level)))
                        ctx.stroke(p, with: .color(StrandPalette.accent.opacity(alpha)),
                                   style: StrokeStyle(lineWidth: 0.8, dash: alpha < 0.3 ? [] : [4, 3]))
                    }
                }
                for m in marks where m >= t0 {
                    var p = Path()
                    p.move(to: CGPoint(x: x(m), y: 0)); p.addLine(to: CGPoint(x: x(m), y: size.height))
                    ctx.stroke(p, with: .color(.green.opacity(0.7)), lineWidth: 1.5)
                }
                var path = Path()
                for (i, pt) in pts.enumerated() {
                    let q = CGPoint(x: x(pt.t), y: y(pt.v))
                    if i == 0 { path.move(to: q) } else { path.addLine(to: q) }
                }
                ctx.stroke(path, with: .color(StrandPalette.accent), style: StrokeStyle(lineWidth: 1.6, lineJoin: .round))
            }
            .frame(height: 90)
            .background(RoundedRectangle(cornerRadius: 8).fill(StrandPalette.surfaceInset))
            .clipShape(RoundedRectangle(cornerRadius: 8))
        }
    }
}
