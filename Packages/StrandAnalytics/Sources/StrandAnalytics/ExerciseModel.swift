import Foundation
import WhoopProtocol

// ExerciseModel.swift — a small on-device model that learns YOUR exercises from sets you record.
//
// A sliding window (4 s, every 0.5 s) of the wrist IMU is reduced to ten numbers. Training keeps the
// windows of each recorded set under its exercise name; guessing is a k-nearest-neighbour vote over them.
//
// The features are in the SENSOR frame on purpose: which way gravity points through the strap is what
// separates a push-up (hand below elbow) from a pull-up (hand above). So the strap has to be worn the same
// way as when it was trained; move it and retrain.
//
// A guess is "nothing" (nil) when the wrist is still, when the window is unlike every trained one, or when
// the nearest neighbours are windows the user recorded as `nothingLabel`.

/// One sliding window, ready to train on or classify.
public struct MotionWindow: Equatable, Sendable {
    /// Engine-clock time of the window's last sample.
    public var t: Double
    public var features: [Double]
    /// Too little movement to be part of a set.
    public var still: Bool

    public init(t: Double, features: [Double], still: Bool) {
        self.t = t; self.features = features; self.still = still
    }
}

/// Turns the 100 Hz stream into `MotionWindow`s.
public struct MotionWindower {
    public static let windowS = 4.0
    static let hopSamples = 12          // ≈0.5 s at 25 Hz
    static let rate = 25.0

    private var accel: [SIMD3<Double>] = []
    private var gyro: [SIMD3<Double>] = []
    private var sinceEmit = 0
    private var lastEndS: Double?

    public init() {}

    /// Feed one frame of samples whose last sample is at engine time `endS`.
    public mutating func push(_ samples: [RawImuSample], sampleRateHz: Int, endS: Double) -> [MotionWindow] {
        guard sampleRateHz > 0, !samples.isEmpty else { return [] }
        let duration = Double(samples.count) / Double(sampleRateHz)
        if let last = lastEndS, abs(endS - duration - last) > 0.5 {   // a gap: don't join across it
            accel = []; gyro = []; sinceEmit = 0
        }
        lastEndS = endS
        let factor = max(1, Int((Double(sampleRateHz) / Self.rate).rounded()))
        let size = Int(Self.windowS * Self.rate)
        var out = [MotionWindow]()
        var i = 0
        while i + factor <= samples.count {
            var a = SIMD3<Double>.zero, w = SIMD3<Double>.zero
            for s in samples[i..<(i + factor)] {
                a += SIMD3(s.ax, s.ay, s.az); w += SIMD3(s.gx, s.gy, s.gz)
            }
            accel.append(a / Double(factor)); gyro.append(w / Double(factor))
            i += factor
            if accel.count > size { accel.removeFirst(); gyro.removeFirst() }
            sinceEmit += 1
            if accel.count == size, sinceEmit >= Self.hopSamples {
                sinceEmit = 0
                let t = endS - Double(samples.count - i) / Double(sampleRateHz)
                out.append(Self.window(accel: accel, gyro: gyro, t: t))
            }
        }
        return out
    }

    static func window(accel: [SIMD3<Double>], gyro: [SIMD3<Double>], t: Double) -> MotionWindow {
        let n = Double(accel.count)
        let mean = accel.reduce(SIMD3<Double>.zero, +) / n
        var variance = SIMD3<Double>.zero, rot = SIMD3<Double>.zero
        for a in accel { variance += (a - mean) * (a - mean) }
        for w in gyro { rot += w * w }
        variance /= n; rot /= n
        let mags = accel.map { ($0 * $0).sum().squareRoot() }
        let magMean = mags.reduce(0, +) / n
        let magStd = (mags.reduce(0) { $0 + ($1 - magMean) * ($1 - magMean) } / n).squareRoot()
        let std = SIMD3(variance.x.squareRoot(), variance.y.squareRoot(), variance.z.squareRoot())
        let rms = SIMD3(rot.x.squareRoot(), rot.y.squareRoot(), rot.z.squareRoot())
        // Each divided by about one "meaningful difference", so distances compare like with like.
        let features = [mean.x / 0.35, mean.y / 0.35, mean.z / 0.35,
                        std.x / 0.12, std.y / 0.12, std.z / 0.12,
                        rms.x / 60, rms.y / 60, rms.z / 60,
                        magStd / 0.08]
        let still = variance.sum().squareRoot() < 0.045 && rot.sum().squareRoot() < 15
        return MotionWindow(t: t, features: features, still: still)
    }
}

/// The trained examples and the classifier over them.
public struct ExerciseModel: Equatable, Codable, Sendable {

    /// Label for recordings of NOT exercising (resting, walking about).
    public static let nothingLabel = "Nothing"
    /// Exercises offered for training before any are added.
    public static let presets = ["Squat", "Pull-up", "Push-up", "Biceps curl", "Overhead press"]

    static let neighbours = 7
    /// RMS feature distance beyond which a window is unlike everything trained.
    static let maxDistance = 0.9
    /// Cap per set (≈45 s), so one long set can't outvote the rest.
    static let maxWindowsPerSet = 90

    public struct TrainingSet: Equatable, Codable, Sendable, Identifiable {
        public var id: UUID
        public var label: String
        public var windows: [[Double]]
    }

    public struct Prediction: Equatable, Sendable {
        /// Nil means "nothing".
        public var label: String?
        /// 0…1 share of the neighbour vote. Not a calibrated probability.
        public var confidence: Double
    }

    public private(set) var sets: [TrainingSet] = []

    public init() {}

    /// Trained exercises, excluding the "nothing" recordings.
    public var exercises: [String] {
        var seen = [String]()
        for s in sets where s.label != Self.nothingLabel && !seen.contains(s.label) { seen.append(s.label) }
        return seen
    }

    public func setCount(_ label: String) -> Int { sets.filter { $0.label == label }.count }

    /// Learn one set. Re-using an `id` replaces that set (a corrected label). False if there was nothing
    /// to learn from.
    @discardableResult
    public mutating func add(label: String, windows: [MotionWindow], id: UUID = UUID()) -> Bool {
        var kept = windows.map(\.features)
        guard !kept.isEmpty else { return false }
        if kept.count > Self.maxWindowsPerSet {
            let step = Double(kept.count) / Double(Self.maxWindowsPerSet)
            kept = (0..<Self.maxWindowsPerSet).map { kept[Int(Double($0) * step)] }
        }
        sets.removeAll { $0.id == id }
        sets.append(TrainingSet(id: id, label: label, windows: kept))
        return true
    }

    public mutating func removeLast(_ label: String) {
        if let i = sets.lastIndex(where: { $0.label == label }) { sets.remove(at: i) }
    }

    public mutating func removeAll() { sets = [] }

    /// The windows of a recording worth learning. `spans` are the rep sets the engine found in it; they
    /// cut off the walk to and from the Start/Done button. Without any, trim 3 s from each end.
    public static func trainingWindows(_ recording: [MotionWindow], spans: [ClosedRange<Double>],
                                       label: String) -> [MotionWindow] {
        if label == nothingLabel { return recording.filter { !$0.still } }
        let mid = MotionWindower.windowS / 2
        if !spans.isEmpty {
            return recording.filter { w in !w.still && spans.contains { $0.contains(w.t - mid) } }
        }
        guard let first = recording.first?.t, let last = recording.last?.t else { return [] }
        return recording.filter { !$0.still && $0.t >= first + 3 && $0.t <= last - 3 }
    }

    public func classify(_ window: MotionWindow) -> Prediction {
        guard !window.still else { return Prediction(label: nil, confidence: 1) }
        var near: [(label: String, d: Double)] = []
        for s in sets {
            for v in s.windows where v.count == window.features.count {
                var sum = 0.0
                for i in 0..<v.count { let d = v[i] - window.features[i]; sum += d * d }
                let d = (sum / Double(v.count)).squareRoot()
                if near.count < Self.neighbours || d < near[near.count - 1].d {
                    let at = near.firstIndex { $0.d > d } ?? near.count
                    near.insert((s.label, d), at: at)
                    if near.count > Self.neighbours { near.removeLast() }
                }
            }
        }
        guard let closest = near.first, closest.d <= Self.maxDistance else {
            return Prediction(label: nil, confidence: 1)
        }
        var votes = [String: Double]()
        for n in near where n.d <= Self.maxDistance { votes[n.label, default: 0] += 1 / (n.d + 0.1) }
        let total = votes.values.reduce(0, +)
        let best = votes.max { $0.value != $1.value ? $0.value < $1.value : $0.key > $1.key }!
        return Prediction(label: best.key == Self.nothingLabel ? nil : best.key, confidence: best.value / total)
    }

    /// The exercise most of a finished set's windows were guessed as, if enough of them agree.
    public static func majority(_ labels: [String?]) -> String? {
        var votes = [String: Int]()
        for case let l? in labels { votes[l, default: 0] += 1 }
        guard let best = votes.max(by: { $0.value != $1.value ? $0.value < $1.value : $0.key > $1.key }),
              Double(best.value) >= 0.4 * Double(labels.count) else { return nil }
        return best.key
    }
}

/// Steadies the live guess: a label shows once 3 of the last 5 windows (2.5 s) agree.
public struct GuessSmoother {
    private var recent: [String?] = []
    public init() {}

    public mutating func push(_ label: String?) -> String? {
        recent.append(label)
        if recent.count > 5 { recent.removeFirst() }
        for case let l? in recent where recent.filter({ $0 == l }).count >= 3 { return l }
        return nil
    }
}
