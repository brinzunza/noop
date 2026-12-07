import SwiftUI
import StrandDesign
import StrandAnalytics

// MotionLabView.swift — "Motion Lab": watch the strap's raw movement live, and let it count your sets.
//
// Streams the strap's raw 100 Hz 6-axis IMU (accelerometer + gyroscope) and shows
//   • live scrolling graphs of the last 10 s of accelerometer and gyroscope,
//   • the 1-D "rep signal" the counter is following, with its rep band and rep marks,
//   • TRAIN mode: record sets of an exercise so the on-device model learns it (`ExerciseModel`),
//   • GUESS mode: the exercise guessed from a sliding window (or "Nothing"),
//   • SESSION mode: a running log of sets and reps, whose names you can correct (which also trains).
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
    @State private var naming: TrackedSet?
    @State private var customName = ""
    @State private var confirmClear = false
    @State private var confirmForget = false
    @State private var mode = Mode.session

    private enum Mode: String, CaseIterable { case session = "Session", guess = "Guess", train = "Train" }

    var body: some View {
        VStack(alignment: .leading, spacing: NoopMetrics.sectionSpacing) {
            controlCard
            Picker("Mode", selection: $mode) {
                ForEach(Mode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .disabled(stream.training != nil)
            switch mode {
            case .session:
                sessionCard
                if !stream.tracker.sets.isEmpty { setsCard }
            case .guess: guessCard
            case .train: trainCard
            }
            if stream.isStreaming || stream.packets > 0 { graphsCard }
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
            Text("The model also learns this set under that name.")
        }
        .confirmationDialog("Forget all training?", isPresented: $confirmForget, titleVisibility: .visible) {
            Button("Forget all training", role: .destructive) { stream.forgetTraining() }
            Button("Cancel", role: .cancel) { }
        }
        .confirmationDialog("Clear this session?", isPresented: $confirmClear, titleVisibility: .visible) {
            Button("Clear session and graphs", role: .destructive) { stream.reset() }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text("Your training is kept.")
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
                    Text("Wear the strap the same way each time and tap Start. It stops by itself after 90 minutes.")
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
                    if !stream.tracker.sets.isEmpty || stream.packets > 0 {
                        Button("Clear") { confirmClear = true }.buttonStyle(.bordered)
                    }
                }
            }
        }
    }

    // MARK: Session

    private var sessionCard: some View {
        let current = stream.tracker.current
        return StrandCard(tint: current != nil ? StrandPalette.accent : nil) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .firstTextBaseline) {
                    Text(sessionTitle).font(StrandFont.title2).foregroundColor(StrandPalette.textPrimary)
                        .lineLimit(2).minimumScaleFactor(0.7)
                    Spacer()
                    if stream.sessionActive || !stream.tracker.sets.isEmpty {
                        Text(Self.mmss(Int(stream.sessionEndS - stream.sessionStartS)))
                            .font(StrandFont.captionNumber).foregroundColor(StrandPalette.textSecondary)
                    }
                }
                if let current {
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Text("\(current.reps)")
                            .font(StrandFont.number(64, weight: .bold))
                            .foregroundColor(StrandPalette.accent)
                            .monospacedDigit()
                        VStack(alignment: .leading, spacing: 2) {
                            Text(current.reps == 1 ? "rep" : "reps").font(StrandFont.subhead)
                                .foregroundColor(StrandPalette.textPrimary)
                            Text("Set \(setNumber(of: current.exercise))").font(StrandFont.caption)
                                .foregroundColor(StrandPalette.textSecondary)
                        }
                    }
                }
                if let note = sessionNote {
                    Text(note).font(StrandFont.footnote).foregroundColor(StrandPalette.textSecondary)
                }
                ForEach(totals, id: \.exercise) { total in
                    HStack {
                        Text(total.exercise).font(StrandFont.subhead.weight(.semibold))
                            .foregroundColor(StrandPalette.textPrimary)
                        Spacer()
                        Text("\(total.sets) \(total.sets == 1 ? "set" : "sets") · \(total.reps) reps")
                            .font(StrandFont.bodyNumber).foregroundColor(StrandPalette.textPrimary)
                    }
                }
                sessionButton
            }
        }
    }

    @ViewBuilder private var sessionButton: some View {
        if stream.sessionActive {
            Button {
                stream.endSession()
                stop()
            } label: {
                Label("End session", systemImage: "stop.fill").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent).tint(.red)
        } else {
            Button {
                if !stream.isStreaming { startFailed = !start() }
                stream.startSession()
            } label: {
                Label("Start session", systemImage: "figure.strengthtraining.traditional").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .disabled(!connected || stream.model.exercises.isEmpty || stream.training != nil)
        }
    }

    private var sessionTitle: String {
        if let current = stream.tracker.current { return current.exercise }
        if stream.sessionActive { return stream.tracker.sets.isEmpty ? "Ready" : "Resting" }
        return stream.tracker.sets.isEmpty ? "Workout session" : "Session finished"
    }

    private var sessionNote: String? {
        if stream.model.exercises.isEmpty { return "Train at least one exercise first (Train tab)." }
        guard stream.sessionActive else {
            return stream.tracker.sets.isEmpty ? "Sets and reps are logged automatically as you train." : nil
        }
        guard stream.tracker.current == nil else { return nil }
        if let last = stream.tracker.sets.last {
            return "Rest \(Self.mmss(max(0, Int(stream.engineNow - last.endS)))) · last: \(last.exercise), \(last.reps) reps"
        }
        return "Start your first set. It shows up a few seconds in."
    }

    /// Sets and reps per exercise, in the order first done. Includes the set in progress.
    private var totals: [(exercise: String, sets: Int, reps: Int)] {
        var out: [(exercise: String, sets: Int, reps: Int)] = []
        for s in stream.tracker.sets + [stream.tracker.current].compactMap({ $0 }) {
            if let i = out.firstIndex(where: { $0.exercise == s.exercise }) {
                out[i].sets += 1; out[i].reps += s.reps
            } else {
                out.append((s.exercise, 1, s.reps))
            }
        }
        return out
    }

    private func setNumber(of exercise: String) -> Int {
        stream.tracker.sets.filter { $0.exercise == exercise }.count + 1
    }

    // MARK: Guess

    private var guessCard: some View {
        StrandCard(tint: stream.guess != nil ? StrandPalette.accent : nil) {
            VStack(alignment: .leading, spacing: 6) {
                Text(headline)
                    .font(StrandFont.title2)
                    .foregroundColor(StrandPalette.textPrimary)
                    .lineLimit(2)
                    .minimumScaleFactor(0.7)
                if let sub = guessSubtitle {
                    Text(sub).font(StrandFont.footnote).foregroundColor(StrandPalette.textSecondary)
                }
            }
        }
    }

    private var headline: String {
        if stream.model.exercises.isEmpty { return "Nothing trained yet" }
        if !stream.isStreaming { return "Stream stopped" }
        return stream.guess ?? "Nothing"
    }

    private var guessSubtitle: String? {
        if stream.model.exercises.isEmpty {
            return "Switch to Train and record a few sets of each exercise, then come back to guess."
        }
        guard stream.isStreaming else { return nil }
        if stream.guess != nil {
            return stream.guessConfidence >= 0.75 ? "Confident" : "Not sure"
        }
        return "A guess appears a few seconds into a set."
    }

    // MARK: Train

    private var trainCard: some View {
        StrandCard {
            VStack(alignment: .leading, spacing: 12) {
                Text("Train").font(StrandFont.headline).foregroundColor(StrandPalette.textPrimary)
                Text(stream.sessionActive
                     ? "End your session to record training sets."
                     : stream.isStreaming
                     ? "Tap Train, do one set (at least 3 reps), then tap Done. A few sets of each works best."
                     : "Start the motion stream above to record training sets.")
                    .font(StrandFont.footnote).foregroundColor(StrandPalette.textSecondary)
                ForEach(stream.trainableLabels, id: \.self) { label in
                    trainRow(label)
                }
                if let note = stream.trainingNote {
                    Text(note).font(StrandFont.footnote).foregroundColor(StrandPalette.textSecondary)
                }
                if !stream.model.sets.isEmpty {
                    Button("Forget all training") { confirmForget = true }
                        .buttonStyle(.borderless).font(StrandFont.caption)
                }
            }
        }
    }

    private func trainRow(_ label: String) -> some View {
        let count = stream.model.setCount(label)
        let recording = stream.training == label
        return HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(label == ExerciseModel.nothingLabel ? "Nothing (rest, walking)" : label)
                    .font(StrandFont.subhead.weight(.semibold))
                    .foregroundColor(StrandPalette.textPrimary)
                if recording {
                    Text(stream.engine.phase == .counting ? "Recording · \(stream.engine.reps) reps" : "Recording…")
                        .font(StrandFont.caption).foregroundColor(.red)
                }
            }
            Spacer()
            Text("\(count) \(count == 1 ? "set" : "sets")")
                .font(StrandFont.captionNumber)
                .foregroundColor(count == 0 ? StrandPalette.textTertiary : StrandPalette.textPrimary)
            if recording {
                Button("Cancel") { stream.cancelTraining() }.buttonStyle(.borderless)
                Button("Done") { stream.finishTraining() }.buttonStyle(.borderedProminent).tint(.red)
            } else {
                Button("Train") { stream.startTraining(label) }
                    .buttonStyle(.bordered)
                    .disabled(!stream.isStreaming || stream.training != nil || stream.sessionActive)
            }
        }
        .contextMenu {
            if count > 0 {
                Button("Remove last trained set", role: .destructive) { stream.removeLastTraining(label) }
            }
        }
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
            VStack(alignment: .leading, spacing: 10) {
                Text("Sets").font(StrandFont.headline).foregroundColor(StrandPalette.textPrimary)
                ForEach(Array(stream.tracker.sets.enumerated()), id: \.element.id) { i, s in
                    setRow(s, number: i + 1)
                }
            }
        }
    }

    private func setRow(_ s: TrackedSet, number: Int) -> some View {
        HStack(spacing: 10) {
            Text("\(number)").font(StrandFont.captionNumber).frame(width: 22)
                .foregroundColor(StrandPalette.textTertiary)
            Text(s.exercise).font(StrandFont.subhead).foregroundColor(StrandPalette.textPrimary)
            Spacer()
            Text("\(s.reps) reps").font(StrandFont.bodyNumber).foregroundColor(StrandPalette.textPrimary)
            Menu {
                ForEach(stream.trainableLabels.filter { $0 != ExerciseModel.nothingLabel }, id: \.self) { name in
                    Button(name) { stream.nameSet(s.id, as: name) }
                }
                Divider()
                Button("Other…") { customName = ""; naming = s }
                Button("Delete set", role: .destructive) { stream.deleteSet(s.id) }
            } label: {
                Label("Edit set", systemImage: "tag").labelStyle(.iconOnly)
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
                Text("Exercise names come from a small model trained on the sets you record: it compares the last 4 seconds of wrist movement with them. During a session a set starts when it recognises an exercise, reps are counted from your movement, and the set ends about 8 seconds after you stop.")
                    .font(StrandFont.footnote).foregroundColor(StrandPalette.textSecondary)
                Text("Wear the strap the same way as when you trained it. Recording some Nothing (walking, setting up) cuts false guesses. Streaming continues if you leave this screen; tap Stop to end it.")
                    .font(StrandFont.footnote).foregroundColor(StrandPalette.textSecondary)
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
