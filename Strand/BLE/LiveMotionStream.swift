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
// TAUGHT EXERCISES. Names the user gives sets are kept as `ExerciseTemplate`s in UserDefaults
// (on-device only, like every other setting) and reloaded into the engine, so recognition improves with
// use. See `ExerciseRecognizer` for what the recogniser can and cannot tell apart.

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

    /// `UserDefaults` key for the taught exercises (JSON `[ExerciseTemplate]`).
    static let templatesKey = "motionLab.templates.v1"
    /// Auto-stop guard: the IMU producer is a battery cost, so a forgotten stream ends itself.
    public static let maxStreamSeconds: TimeInterval = 90 * 60

    @Published public private(set) var isStreaming = false
    @Published public private(set) var graph = MotionGraphWindow()
    @Published public private(set) var packets = 0
    @Published public private(set) var lastPacketAt: Date?
    @Published public private(set) var startedAt: Date?

    // Engine state, republished after each frame.
    @Published public private(set) var engine = RepSetEngine.Status()
    @Published public private(set) var sets: [DetectedSet] = []
    @Published public private(set) var trace: [RepTracePoint] = []
    @Published public private(set) var traceCenter: Double?
    @Published public private(set) var traceHalf: Double?
    @Published public private(set) var repMarks: [Double] = []
    @Published public private(set) var engineNow = 0.0
    @Published public private(set) var templates: [ExerciseTemplate] = []
    /// A cardio rhythm (walking / running) was seen since the last reset — the screen says so instead of
    /// silently ignoring it.
    @Published public private(set) var cardioSeen = false

    private let rep = RepSetEngine()
    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.templatesKey),
           let saved = try? JSONDecoder().decode([ExerciseTemplate].self, from: data) {
            templates = saved
            rep.templates = saved
        }
    }

    // MARK: Lifecycle (called by BLEManager around the strap commands)

    func begin(now: Date = Date()) {
        reset()
        isStreaming = true
        startedAt = now
    }

    func end() {
        guard isStreaming else { return }
        isStreaming = false
        rep.breakStream()
        publishEngine()
    }

    /// The BLE link dropped: the producer is gone, so the stream is over. Finished sets are kept.
    public func noteLinkLost() { end() }

    /// Forget the graph, the sets and the rep trace. Taught exercises are kept.
    public func reset() {
        rep.resetSession()
        graph.clear()
        packets = 0; lastPacketAt = nil; cardioSeen = false
        publishEngine()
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
        publishEngine()
    }

    private func publishEngine() {
        engine = rep.status
        sets = rep.sets
        trace = rep.trace
        traceCenter = rep.traceCenter
        traceHalf = rep.traceHalfAmplitude
        repMarks = rep.repMarksS
        engineNow = rep.nowS
    }

    // MARK: Naming sets (teaches the recogniser)

    /// Name a finished set; its features become / refine a template, saved on-device.
    public func nameSet(_ id: UUID, as name: String) {
        guard rep.relabel(setId: id, as: name) else { return }
        templates = rep.templates
        if let data = try? JSONEncoder().encode(templates) { defaults.set(data, forKey: Self.templatesKey) }
        // Re-publish so every set row shows the new name.
        sets = rep.sets
    }

    /// Forget every taught exercise (and persist that).
    public func forgetTaughtExercises() {
        rep.templates = []
        templates = []
        defaults.removeObject(forKey: Self.templatesKey)
    }

    // MARK: Derived display values

    /// Exercises users commonly name, offered before free text. Order is display order.
    public static let commonExercises = [
        "Squat", "Push-up", "Biceps curl", "Overhead press", "Lateral raise", "Deadlift", "Lunge",
        "Bench press", "Row", "Triceps extension", "Sit-up", "Russian twist",
    ]

    /// 1-based set number of the open or last set within its exercise block, for "Squat · set 3".
    public func setNumber(for name: String) -> Int {
        var n = 0
        for s in sets.reversed() { if s.exercise == name { n += 1 } else { break } }
        return n
    }
}
