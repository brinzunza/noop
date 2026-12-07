import Foundation
import Combine
import WhoopProtocol
import StrandAnalytics

// LiveMotionStream.swift — the live raw-IMU feed behind the Motion Lab screen.
//
// WHAT IT DOES. While the user has the stream running, every decoded one-second IMU frame (WHOOP 5/MG
// 1,244-byte buffer or WHOOP 4.0 1,928-byte record) lands here from `BLEManager`. It keeps a rolling
// ~10 s window of the six raw channels for the graphs, and feeds the same frames to a `RepSetEngine`
// that finds sets, counts reps and names the exercise. Nothing here touches the strap: `BLEManager`
// owns the START_RAW_DATA / TOGGLE_IMU_MODE writes (`startLiveMotion` / `stopLiveMotion`) and calls
// `begin()` / `end()` around them.
//
// COST. `ingest` is called for EVERY inbound frame on the BLE path, so it returns after one integer
// compare unless the stream is running and the frame has an IMU length. Nothing is stored to disk: the
// graph window and the finished sets live in memory and are dropped with `reset()`. (The raw-data
// collector remains the way to keep raw IMU.)
//
// TRAINING. The user records a set under an exercise name (`startTraining` / `finishTraining`), or corrects
// a tracked set's name; either way its sliding windows go into an `ExerciseModel`, saved as one JSON file
// in Application Support (on-device only). While streaming, the model guesses each new window.
//
// SESSIONS. Between `startSession` and `endSession` the guesses also feed a `SessionTracker`, which logs
// sets and reps. The log stays in memory until the next session or `reset()`.

/// The rolling raw-channel window the graphs draw. All arrays have the same length.
public struct MotionGraphWindow: Equatable {
    public static let sampleRateHz = 100
    public static let seconds = 10
    public static let capacity = sampleRateHz * seconds

    public var ax: [Float] = [], ay: [Float] = [], az: [Float] = []   // g
    public var gx: [Float] = [], gy: [Float] = [], gz: [Float] = []   // °/s
    /// Engine-clock time (seconds) of the LAST sample, so the rep trace and graphs share a time axis.
    public var endS: Double = 0

    public var count: Int { ax.count }

    mutating func append(_ samples: [RawImuSample]) {
        for s in samples {
            ax.append(Float(s.ax)); ay.append(Float(s.ay)); az.append(Float(s.az))
            gx.append(Float(s.gx)); gy.append(Float(s.gy)); gz.append(Float(s.gz))
        }
        let extra = ax.count - Self.capacity
        if extra > 0 {
            ax.removeFirst(extra); ay.removeFirst(extra); az.removeFirst(extra)
            gx.removeFirst(extra); gy.removeFirst(extra); gz.removeFirst(extra)
        }
    }

    mutating func clear() {
        ax.removeAll(); ay.removeAll(); az.removeAll(); gx.removeAll(); gy.removeAll(); gz.removeAll(); endS = 0
    }
}

@MainActor
public final class LiveMotionStream: ObservableObject {

    /// Auto-stop guard: the IMU producer is a battery cost, so a forgotten stream ends itself.
    public static let maxStreamSeconds: TimeInterval = 90 * 60
    /// Windows remembered for correcting tracked sets (≈100 minutes).
    private static let maxHistory = 12_000

    @Published public private(set) var isStreaming = false
    @Published public private(set) var graph = MotionGraphWindow()
    @Published public private(set) var packets = 0
    @Published public private(set) var lastPacketAt: Date?
    @Published public private(set) var startedAt: Date?

    // Engine state, republished after each frame.
    @Published public private(set) var engine = RepSetEngine.Status()
    @Published public private(set) var trace: [RepTracePoint] = []
    @Published public private(set) var traceCenter: Double?
    @Published public private(set) var traceHalf: Double?
    @Published public private(set) var repMarks: [Double] = []
    @Published public private(set) var engineNow = 0.0
    /// A cardio rhythm (walking / running) was seen since the last reset — the screen says so instead of
    /// silently ignoring it.
    @Published public private(set) var cardioSeen = false

    // The trained model and the live guess.
    @Published public private(set) var model = ExerciseModel()
    /// The exercise being guessed right now; nil means "nothing".
    @Published public private(set) var guess: String?
    @Published public private(set) var guessConfidence = 0.0
    /// The label being recorded, if training.
    @Published public private(set) var training: String?
    /// What the last recording taught.
    @Published public private(set) var trainingNote: String?

    @Published public private(set) var tracker = SessionTracker()
    @Published public private(set) var sessionActive = false
    /// Engine-clock start and end of the session, for its duration.
    @Published public private(set) var sessionStartS = 0.0
    @Published public private(set) var sessionEndS = 0.0

    private let rep = RepSetEngine()
    private let modelURL: URL?
    private var windower = MotionWindower()
    private var smoother = GuessSmoother()
    private var history: [(window: MotionWindow, label: String?)] = []
    private var trainingStartS = 0.0

    public init(modelURL: URL? = LiveMotionStream.defaultModelURL) {
        self.modelURL = modelURL
        if let url = modelURL, let data = try? Data(contentsOf: url),
           let saved = try? JSONDecoder().decode(ExerciseModel.self, from: data) {
            model = saved
        }
    }

    public nonisolated static var defaultModelURL: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("motion-lab-model.json")
    }

    // MARK: Lifecycle (called by BLEManager around the strap commands)

    func begin(now: Date = Date()) {
        resetStream()
        isStreaming = true
        startedAt = now
    }

    func end() {
        guard isStreaming else { return }
        finishTraining()
        endSession()
        isStreaming = false
        guess = nil
        rep.breakStream()
        publishEngine()
    }

    /// The BLE link dropped: the producer is gone, so the stream is over. The session log is kept.
    public func noteLinkLost() { end() }

    /// Forget the graph, the rep trace and the session log. The trained model is kept.
    public func reset() {
        sessionActive = false
        tracker = SessionTracker(); sessionStartS = 0; sessionEndS = 0
        resetStream()
    }

    private func resetStream() {
        rep.resetSession()
        graph.clear()
        packets = 0; lastPacketAt = nil; cardioSeen = false
        windower = MotionWindower(); smoother = GuessSmoother()
        history = []
        guess = nil; training = nil; trainingNote = nil
        publishEngine()
    }

    // MARK: Session

    /// Start a fresh session log. The stream must be running.
    public func startSession() {
        guard isStreaming, training == nil, !sessionActive else { return }
        tracker = SessionTracker()
        sessionActive = true
        sessionStartS = engineNow; sessionEndS = engineNow
    }

    public func endSession() {
        guard sessionActive else { return }
        sessionActive = false
        sessionEndS = engineNow
        tracker.finish()
    }

    // MARK: Frame intake

    /// Offer one reassembled BLE frame. Cheap no-op unless streaming and IMU-length.
    func ingest(frame: [UInt8], now: Date = Date()) {
        guard isStreaming,
              frame.count == Whoop5RawImu.bufferLength || frame.count == Whoop4RawImu.frameLength,
              let imu = RawImuDecoder.decode(frame) else { return }
        if let started = startedAt, now.timeIntervalSince(started) > Self.maxStreamSeconds {
            end()
            return
        }
        ingest(decoded: imu, now: now)
    }

    /// Test seam / replay entry: take an already-decoded frame.
    func ingest(decoded imu: Whoop5ImuFrame, now: Date = Date()) {
        packets += 1
        lastPacketAt = now
        var g = graph
        g.append(imu.samples)
        let events = rep.push(imu)
        g.endS = rep.nowS
        graph = g
        if events.contains(.cardioStarted) { cardioSeen = true }
        var t = tracker
        if sessionActive { t.push(samples: imu.samples, sampleRateHz: imu.sampleRateHz, endS: rep.nowS) }
        for w in windower.push(imu.samples, sampleRateHz: imu.sampleRateHz, endS: rep.nowS) {
            let p = model.classify(w)
            history.append((w, p.label))
            guess = smoother.push(p.label)
            if p.label == guess { guessConfidence = p.confidence }
            if sessionActive { t.push(window: w, label: p.label) }
        }
        if sessionActive { tracker = t; sessionEndS = rep.nowS }
        if history.count > Self.maxHistory { history.removeFirst(history.count - Self.maxHistory) }
        publishEngine()
    }

    private func publishEngine() {
        engine = rep.status
        trace = rep.trace
        traceCenter = rep.traceCenter
        traceHalf = rep.traceHalfAmplitude
        repMarks = rep.repMarksS
        engineNow = rep.nowS
    }

    // MARK: Training

    /// Start recording a set of `label` (or of `ExerciseModel.nothingLabel`).
    public func startTraining(_ label: String) {
        guard isStreaming, training == nil, !sessionActive else { return }
        rep.breakStream()                       // whatever came before is not part of this set
        training = label
        trainingStartS = rep.nowS
        trainingNote = nil
        publishEngine()
    }

    /// Stop recording and learn from it.
    public func finishTraining() {
        guard let label = training else { return }
        training = nil
        rep.breakStream()                       // close the set still being counted
        let done = rep.sets.filter { $0.startS >= trainingStartS - 0.5 }
        let isNothing = label == ExerciseModel.nothingLabel
        let recording = history.map(\.window).filter { $0.t - MotionWindower.windowS >= trainingStartS - 0.5 }
        let spans = done.map { ($0.startS - 0.5)...$0.endS }
        if model.add(label: label, windows: ExerciseModel.trainingWindows(recording, spans: spans, label: label)) {
            let reps = done.reduce(0) { $0 + $1.reps }
            trainingNote = isNothing || reps == 0 ? "Learned \(label)." : "Learned \(label) from \(reps) reps."
            save()
        } else {
            trainingNote = "Nothing learned: not enough movement. Do at least 3 reps before tapping Done."
        }
        publishEngine()
    }

    public func cancelTraining() {
        training = nil
        trainingNote = nil
    }

    /// Correct a tracked set's exercise. That set also becomes training for the name.
    public func nameSet(_ id: UUID, as name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, let s = tracker.sets.first(where: { $0.id == id }) else { return }
        tracker.rename(id, to: name)
        let mid = MotionWindower.windowS / 2
        let windows = history.map(\.window).filter { !$0.still && $0.t - mid >= s.startS && $0.t - mid <= s.endS }
        if model.add(label: name, windows: windows, id: id) { save() }
    }

    public func deleteSet(_ id: UUID) { tracker.delete(id) }

    public func removeLastTraining(_ label: String) {
        model.removeLast(label)
        save()
    }

    public func forgetTraining() {
        model.removeAll()
        save()
    }

    private func save() {
        guard let url = modelURL, let data = try? JSONEncoder().encode(model) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }

    // MARK: Derived display values

    /// Rows of the Train list: the presets, anything else trained, then "Nothing".
    public var trainableLabels: [String] {
        ExerciseModel.presets + model.exercises.filter { !ExerciseModel.presets.contains($0) }
            + [ExerciseModel.nothingLabel]
    }
}
