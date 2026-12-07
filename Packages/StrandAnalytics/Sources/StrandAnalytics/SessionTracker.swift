import Foundation
import WhoopProtocol

// SessionTracker.swift — a workout log kept from the live stream: which exercise, how many sets and reps.
//
// The trained model decides WHEN a set is happening (its sliding-window guess names an exercise); this
// counts the reps inside it and closes it when the guess goes back to nothing. So fidgeting and walking
// don't become sets unless the model mistakes them for an exercise.
//
// Reps are recounted from the whole set on every update (dominant axis of the accelerometer, then the same
// hysteresis counter `RepSetEngine` uses), so the axis settles as the set goes on and the live number can
// correct itself by one. The axis and rep band come only from the stretches where the arm is moving in the
// set's usual position: getting into position, or dropping the arm in a pause, moves the wrist far more
// than a rep does and would otherwise swamp them. Time is the engine clock. Single-threaded: the caller serializes the pushes.

/// One set in a session.
public struct TrackedSet: Equatable, Sendable, Identifiable {
    public var id: UUID
    public var exercise: String
    public var reps: Int
    public var startS: Double
    public var endS: Double

    public init(id: UUID = UUID(), exercise: String, reps: Int, startS: Double, endS: Double) {
        self.id = id; self.exercise = exercise; self.reps = reps; self.startS = startS; self.endS = endS
    }
}

public struct SessionTracker {

    static let rate = 25.0
    /// No exercise recognised for this long ends the set (a shorter pause mid-set doesn't).
    static let endAfterS = 8.0
    /// A different exercise recognised this many windows running (≈6 s) starts a new set.
    static let switchWindows = 12
    static let minReps = 2
    /// The first recognised window already holds about this much of the set.
    static let leadS = 3.0
    /// Windows keep naming the exercise about this long after the last rep.
    static let tailS = 2.0
    /// Left out at each end when finding the axis.
    static let edgeS = 3.0

    public private(set) var sets: [TrackedSet] = []
    /// The set in progress.
    public private(set) var current: TrackedSet?

    private var accel: [(t: Double, a: SIMD3<Double>)] = []
    private var recent: [(t: Double, label: String?)] = []
    private var smoother = GuessSmoother()
    private var votes: [String?] = []
    private var lastActiveS = 0.0
    private var other: (label: String, fromS: Double, count: Int)?

    public init() {}

    /// Buffer one frame of samples whose last sample is at engine time `endS`. Call before `push(window:)`.
    public mutating func push(samples: [RawImuSample], sampleRateHz: Int, endS: Double) {
        guard sampleRateHz > 0 else { return }
        let factor = max(1, Int((Double(sampleRateHz) / Self.rate).rounded()))
        var i = 0
        while i + factor <= samples.count {
            var a = SIMD3<Double>.zero
            for s in samples[i..<(i + factor)] { a += SIMD3(s.ax, s.ay, s.az) }
            i += factor
            accel.append((endS - Double(samples.count - i) / Double(sampleRateHz), a / Double(factor)))
        }
        // Keep the open set, or just enough to back-date the next one.
        let keepFrom = current?.startS ?? endS - 12
        if let first = accel.firstIndex(where: { $0.t >= keepFrom }), first > 0 { accel.removeFirst(first) }
    }

    /// Take the model's label for one window (nil = nothing).
    public mutating func push(window: MotionWindow, label: String?) {
        let t = window.t
        recent.append((t, label))
        if recent.count > 5 { recent.removeFirst() }
        let steady = smoother.push(label)

        guard let set = current else {
            if let steady, let first = recent.first(where: { $0.label == steady }) {
                open(steady, from: first.t - Self.leadS, now: t)
            }
            return
        }

        votes.append(label)
        if let steady {
            if steady == set.exercise {
                lastActiveS = t; other = nil
            } else {
                if other?.label != steady { other = (steady, t, 0) }
                other!.count += 1
                if other!.count >= Self.switchWindows {
                    let next = other!
                    close(at: next.fromS - Self.leadS / 2)
                    open(next.label, from: next.fromS - Self.leadS / 2, now: t)
                    return
                }
                lastActiveS = t
            }
        }
        if t - lastActiveS >= Self.endAfterS {
            close(at: lastActiveS)
        } else {
            recount()
        }
    }

    /// Close the set in progress (session ended or the stream stopped).
    public mutating func finish() {
        if current != nil { close(at: lastActiveS) }
        recent = []; smoother = GuessSmoother()
    }

    /// Correct a set's exercise.
    public mutating func rename(_ id: UUID, to name: String) {
        if let i = sets.firstIndex(where: { $0.id == id }) { sets[i].exercise = name }
    }

    public mutating func delete(_ id: UUID) { sets.removeAll { $0.id == id } }

    private mutating func open(_ label: String, from: Double, now: Double) {
        current = TrackedSet(exercise: label, reps: 0, startS: max(0, from), endS: now)
        votes = [label]; lastActiveS = now; other = nil
        recount()
    }

    private mutating func recount(trimTail: Bool = false) {
        guard var set = current else { return }
        set.endS = max(set.startS, lastActiveS - (trimTail ? Self.tailS : 0))
        let all = accel.filter { $0.t >= set.startS && $0.t <= set.endS }
        var core = all.filter { $0.t >= set.startS + Self.edgeS && $0.t <= set.endS - Self.edgeS }
        if core.count < Int(4 * Self.rate) { core = all }
        set.reps = Self.countReps(all.map(\.a), axisFrom: Self.inPosition(core.map(\.a)))
        set.exercise = ExerciseModel.majority(votes) ?? set.exercise
        current = set
    }

    private mutating func close(at endS: Double) {
        lastActiveS = endS
        recount(trimTail: true)
        if let set = current, set.reps >= Self.minReps { sets.append(set) }
        current = nil; votes = []; other = nil
    }

    /// The 4 s blocks that are moving and whose average position is near the set's typical one. A block
    /// spans about a rep or more, so its average stays put through the reps themselves.
    static func inPosition(_ a: [SIMD3<Double>]) -> [SIMD3<Double>] {
        let size = Int(4 * rate)
        var blocks: [(samples: ArraySlice<SIMD3<Double>>, mean: SIMD3<Double>)] = []
        var i = 0
        while i + size / 2 <= a.count {
            let b = a[i..<min(a.count, i + size)]
            let mean = b.reduce(SIMD3<Double>.zero, +) / Double(b.count)
            let spread = (b.reduce(0) { $0 + (($1 - mean) * ($1 - mean)).sum() } / Double(b.count)).squareRoot()
            if spread >= 0.045 { blocks.append((b, mean)) }
            i += size
        }
        guard !blocks.isEmpty else { return a }
        func median(_ v: [Double]) -> Double { v.sorted()[v.count / 2] }
        let typical = SIMD3(median(blocks.map(\.mean.x)), median(blocks.map(\.mean.y)), median(blocks.map(\.mean.z)))
        let kept = blocks.filter { (($0.mean - typical) * ($0.mean - typical)).sum().squareRoot() <= 0.35 }
        return kept.isEmpty ? a : kept.flatMap { $0.samples }
    }

    /// Reps in a stretch of 25 Hz accelerometer data.
    static func countReps(_ a: [SIMD3<Double>], axisFrom core: [SIMD3<Double>]) -> Int {
        guard a.count >= Int(2 * rate), !core.isEmpty else { return 0 }
        let (axis, mean) = RepSetEngine.principalAxis(core)
        func signal(_ v: [SIMD3<Double>]) -> [Double] {
            let raw = v.map { RepSetEngine.dot(axis, $0 - mean) }
            return raw.indices.map { i -> Double in
                let r = max(0, i - 2)...min(raw.count - 1, i + 2)
                return raw[r].reduce(0, +) / Double(r.count)
            }
        }
        let p = signal(a)
        let sorted = signal(core).sorted()
        let n = Double(sorted.count - 1)
        let lo = sorted[Int(0.05 * n)], hi = sorted[Int(0.95 * n)]
        guard hi - lo >= 0.1 else { return 0 }
        var counter = RepSetEngine.RepCounter(center: (hi + lo) / 2, half: (hi - lo) / 2, minGapS: 0.8)
        // Clamp excursions beyond the rep range, so one big arm movement can't widen the counter's band and
        // hide the reps after it.
        let slack = 0.25 * (hi - lo)
        for (i, v) in p.enumerated() { _ = counter.feed(min(hi + slack, max(lo - slack, v)), t: Double(i) / rate) }
        counter.dropEarlyLeadingEntries()
        return counter.entries.count
    }
}
