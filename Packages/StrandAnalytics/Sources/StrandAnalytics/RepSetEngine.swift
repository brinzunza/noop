import Foundation
import WhoopProtocol

// RepSetEngine.swift — streaming rep / set / exercise detection from the strap's raw 100 Hz 6-axis IMU.
//
// Feed it `Whoop5ImuFrame`s (one per second from either strap family) and it emits events as it finds
// sets of repetitions:
//
//   idle ──(window is strongly periodic)──▶ counting ──(no rep for ~2 rep-periods)──▶ idle
//
// IDLE. Every 0.5 s the last ≤10 s of accelerometer data (gravity INCLUDED — for a wrist exercise the
// changing direction of gravity is most of the signal) is projected onto its dominant principal axis,
// giving a 1-D "rep signal". A set is declared when that signal is (a) big enough (≥0.12 g peak-to-peak),
// and (b) periodic: a normalized autocorrelation peak ≥0.75 at a lag of 0.5–5 s (≥2 cycles visible).
// (A slow squat only reaches ~0.2 g peak-to-peak at the wrist, so the amplitude gate is low on purpose —
// the periodicity test, not the size, is what rejects fidgeting.)
// Rhythms faster than `cardioPeriodS` are reported as cardio, not as a lifting set.
//
// COUNTING. The axis is LOCKED when the set starts (so the signal's sign can't flip mid-set), the window
// that triggered the gate is replayed through the counter so the first reps are not lost, and each
// subsequent sample feeds a hysteresis counter: one rep = one excursion to the far side of the signal's
// centre (±0.3 × half-amplitude band), debounced, with centre and amplitude re-estimated on every swing
// so a drifting strap or a fatiguing lifter doesn't break it. The set ends when no rep lands for
// `2.2 × median period` (clamped 3.5–9 s); sets with fewer than `minReps` reps are discarded.
//
// CLASSIFY. At set end the set's `SetFeatures` go to `ExerciseRecognizer` (taught templates first, then
// the built-in movement pattern).
//
// Time is the engine's own clock in seconds since the first sample (samples advance it by their count;
// a gap in the strap's per-frame timestamps advances it by the gap and ends any open set). Single-threaded:
// the caller serializes `push`. Pure Swift on `RawImuSample`; builds and tests with no strap and no BLE.

/// One finished set.
public struct DetectedSet: Equatable, Codable, Sendable, Identifiable {
    public var id: UUID
    public var exercise: String
    public var pattern: MovementPattern
    public var confidence: Double
    public var source: ExerciseGuess.Source
    public var reps: Int
    /// Engine-clock seconds.
    public var startS: Double
    public var endS: Double
    public var repTimesS: [Double]
    public var features: SetFeatures

    public var durationS: Double { endS - startS }

    public init(id: UUID = UUID(), exercise: String, pattern: MovementPattern, confidence: Double,
                source: ExerciseGuess.Source, reps: Int, startS: Double, endS: Double,
                repTimesS: [Double], features: SetFeatures) {
        self.id = id; self.exercise = exercise; self.pattern = pattern; self.confidence = confidence
        self.source = source; self.reps = reps; self.startS = startS; self.endS = endS
        self.repTimesS = repTimesS; self.features = features
    }
}

/// Consecutive sets of the same exercise, for "Squat — 3 sets · 36 reps" style summaries.
public struct ExerciseBlock: Equatable, Identifiable {
    public var id: UUID { sets[0].id }
    public var name: String
    public var sets: [DetectedSet]
    public var totalReps: Int { sets.reduce(0) { $0 + $1.reps } }

    /// Group `sets` (in time order) into runs of the same exercise name.
    public static func blocks(from sets: [DetectedSet]) -> [ExerciseBlock] {
        var out = [ExerciseBlock]()
        for s in sets {
            if var last = out.last, last.name == s.exercise {
                last.sets.append(s); out[out.count - 1] = last
            } else {
                out.append(ExerciseBlock(name: s.exercise, sets: [s]))
            }
        }
        return out
    }
}

/// One point of the rep-signal trace the engine is counting on (for the debug graph).
public struct RepTracePoint: Equatable, Sendable { public var t: Double; public var v: Double }

public final class RepSetEngine {

    public struct Config: Sendable {
        public var minReps = 3
        /// Shortest gap between two counted reps, seconds (debounce).
        public var minRepGapS = 0.6
        /// A periodic rhythm with a period below this is cardio, not a lifting set.
        public var cardioPeriodS = PatternRules.cardioMaxPeriodS
        /// Rep-signal peak-to-peak (5th–95th percentile) needed to consider a window, in g.
        public var gateAmplitudeG = 0.12
        /// Normalized autocorrelation peak needed to call a window periodic.
        public var gateAutocorr = 0.75
        /// How far the autocorrelation must have dipped below its peak (and to ≤0.1) before that peak.
        public var gateProminence = 0.6
        /// A finished set's rep intervals may vary by at most this coefficient of variation (sd / mean).
        /// Lifting is rhythmic (typically 0.05–0.2); chance structure in random motion is not.
        public var maxRepCV = 0.3
        public var windowS = 10.0
        public var minWindowS = 5.0
        public var evalEveryS = 0.5
        /// A gap between frame timestamps above this ends the open set and skips the clock forward.
        public var maxGapS = 3
        public var maxSetS = 600.0
        public init() {}
    }

    public enum Phase: Equatable, Sendable { case idle, counting, cardio }

    public enum Event: Equatable, Sendable {
        case setStarted(atS: Double)
        case rep(count: Int, atS: Double)
        case setEnded(DetectedSet)
        case setDiscarded(reps: Int)
        case cardioStarted
        case cardioEnded
    }

    public struct Status: Equatable, Sendable {
        public var phase: Phase = .idle
        /// Reps in the open set (0 when not counting).
        public var reps = 0
        /// Live best guess for the open set (nil until enough has been seen).
        public var guess: ExerciseGuess?
        public var periodS: Double?
        public var setStartS: Double?
        /// Engine-clock end of the last finished set, for the rest timer.
        public var lastSetEndS: Double?
        public init() {}
    }

    public var config: Config
    /// Taught exercises used by the recogniser. Assign to load saved templates.
    public var templates: [ExerciseTemplate] = []

    public private(set) var status = Status()
    public private(set) var sets: [DetectedSet] = []
    /// Engine-clock "now", seconds.
    public private(set) var nowS = 0.0
    /// The 1-D rep signal over roughly the last 20 s, and the band/rep marks for the open set.
    public private(set) var trace: [RepTracePoint] = []
    public private(set) var traceCenter: Double?
    public private(set) var traceHalfAmplitude: Double?
    public private(set) var repMarksS: [Double] = []

    // MARK: Internal state

    struct Pt { var t: Double; var a: SIMD3<Double>; var w: SIMD3<Double> }

    private var rate = 0, factor = 1, fs = 25.0
    private var accA = SIMD3<Double>(0, 0, 0), accW = SIMD3<Double>(0, 0, 0), accN = 0
    private var lastRaw: [Pt] = []                 // last 2 decimated points, for the 3-tap smoother
    private var buffer: [Pt] = []
    private var sinceEval = 0
    private var lastBaseTs: Int?

    // counting state
    private var axis = SIMD3<Double>(0, 0, 1), axisMean = SIMD3<Double>(0, 0, 0)
    private var counter = RepCounter(center: 0, half: 1, minGapS: 0.6)
    private var setPts: [Pt] = []
    private var gatePeriodS = 2.0
    private var sinceGuess = 0

    public init(config: Config = Config()) { self.config = config }

    // MARK: Public API

    /// Feed one second of IMU. Duplicate timestamps are ignored; a forward jump > `maxGapS` (or a
    /// backward one) ends any open set first.
    @discardableResult
    public func push(_ frame: Whoop5ImuFrame) -> [Event] {
        var events = [Event]()
        if let last = lastBaseTs {
            if frame.baseTs == last { return [] }
            let gap = frame.baseTs - last
            if gap < 0 || gap > config.maxGapS {
                events += breakStream()
                if gap > 1 { nowS += Double(gap - 1) }
            }
        }
        lastBaseTs = frame.baseTs
        events += push(samples: frame.samples, sampleRateHz: frame.sampleRateHz)
        return events
    }

    /// Feed raw samples at `sampleRateHz` (decimated internally to ~25 Hz).
    @discardableResult
    public func push(samples: [RawImuSample], sampleRateHz: Int) -> [Event] {
        guard sampleRateHz > 0 else { return [] }
        var events = [Event]()
        if sampleRateHz != rate {
            if rate != 0 { events += breakStream() }
            rate = sampleRateHz
            factor = max(1, Int((Double(rate) / 25.0).rounded()))
            fs = Double(rate) / Double(factor)
        }
        for s in samples {
            accA += SIMD3(s.ax, s.ay, s.az)
            accW += SIMD3(s.gx, s.gy, s.gz)
            accN += 1
            guard accN == factor else { continue }
            let n = Double(factor)
            let raw = Pt(t: nowS, a: accA / n, w: accW / n)
            accA = .zero; accW = .zero; accN = 0
            nowS += 1.0 / fs
            events += process(smooth(raw))
        }
        return events
    }

    /// End any open set and forget buffered samples (e.g. the stream stopped). Sets already finished stay.
    @discardableResult
    public func breakStream() -> [Event] {
        var events = [Event]()
        if status.phase == .counting { events += finishSet() }
        if status.phase == .cardio { events.append(.cardioEnded) }
        status.phase = .idle
        status.reps = 0; status.guess = nil; status.periodS = nil; status.setStartS = nil
        buffer.removeAll(); lastRaw.removeAll(); setPts.removeAll()
        accA = .zero; accW = .zero; accN = 0; sinceEval = 0
        trace.removeAll(); repMarksS.removeAll(); traceCenter = nil; traceHalfAmplitude = nil
        return events
    }

    /// Forget every finished set and restart the clock. Taught templates are kept.
    public func resetSession() {
        _ = breakStream()
        sets.removeAll()
        status = Status()
        nowS = 0; lastBaseTs = nil
    }

    /// Name a finished set. The set's features are folded into the template of that name (created if
    /// new), so the next set that looks like it is recognised as `name`. Returns false if `id` is unknown.
    @discardableResult
    public func relabel(setId: UUID, as name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let i = sets.firstIndex(where: { $0.id == setId }) else { return false }
        sets[i].exercise = trimmed
        sets[i].source = .taught
        sets[i].confidence = 1
        let key = trimmed.lowercased()
        if let t = templates.firstIndex(where: { $0.id == key }) {
            templates[t].absorb(sets[i].features)
        } else {
            templates.append(ExerciseTemplate(name: trimmed, features: sets[i].features))
        }
        return true
    }

    // MARK: Pipeline

    /// 3-tap causal moving average over the decimated stream (≈ −3 dB near 5 Hz at 25 Hz: well above reps).
    private func smooth(_ raw: Pt) -> Pt {
        lastRaw.append(raw)
        if lastRaw.count > 3 { lastRaw.removeFirst() }
        let n = Double(lastRaw.count)
        var a = SIMD3<Double>.zero, w = SIMD3<Double>.zero
        for p in lastRaw { a += p.a; w += p.w }
        return Pt(t: raw.t, a: a / n, w: w / n)
    }

    private func process(_ pt: Pt) -> [Event] {
        buffer.append(pt)
        let keep = Int(20 * fs)
        if buffer.count > keep + 50 { buffer.removeFirst(buffer.count - keep) }
        switch status.phase {
        case .counting:
            return stepCounting(pt)
        case .idle, .cardio:
            sinceEval += 1
            guard sinceEval >= max(1, Int(config.evalEveryS * fs)) else { return [] }
            sinceEval = 0
            return evaluateIdle()
        }
    }

    private func evaluateIdle() -> [Event] {
        var events = [Event]()
        guard buffer.count >= Int(config.minWindowS * fs) else { return events }
        let win = Array(buffer.suffix(Int(config.windowS * fs)))
        guard let gate = Self.evaluateGate(win, fs: fs, config: config) else {
            if status.phase == .cardio { status.phase = .idle; events.append(.cardioEnded) }
            trace.removeAll(); repMarksS.removeAll(); traceCenter = nil; traceHalfAmplitude = nil
            return events
        }
        // Show the signal the gate is looking at while we wait for a set to be confirmed.
        trace = zip(win, gate.projection).map { RepTracePoint(t: $0.t, v: $1) }
        traceCenter = gate.center; traceHalfAmplitude = gate.half

        if gate.periodS < config.cardioPeriodS {
            if status.phase != .cardio { status.phase = .cardio; events.append(.cardioStarted) }
            return events
        }
        if status.phase == .cardio { status.phase = .idle; events.append(.cardioEnded) }
        return events + startSet(win: win, gate: gate)
    }

    private func startSet(win: [Pt], gate: Gate) -> [Event] {
        axis = gate.axis; axisMean = gate.mean; gatePeriodS = gate.periodS
        var c = RepCounter(center: gate.center, half: gate.half,
                           minGapS: min(config.minRepGapS, 0.5 * gate.periodS))
        for (i, pt) in win.enumerated() { _ = c.feed(gate.projection[i], t: pt.t) }
        // Moving into position before a set (picking up the weights) can cross the band once, ahead of the
        // real reps. A lifter does not speed up on the first rep, so a leading rep that follows its
        // successor by <85 % of the median spacing is that transition, not a rep.
        c.dropEarlyLeadingEntries()
        // The gate said "periodic"; require the replay to actually have found reps before committing.
        guard c.entries.count >= 2, let onset = c.onsetIndex else { return [] }
        counter = c
        setPts = Array(win[onset...])
        status.phase = .counting
        status.reps = c.entries.count
        status.setStartS = win[onset].t
        status.periodS = gate.periodS
        sinceGuess = 0
        repMarksS = c.entries
        refreshGuess()
        var events: [Event] = [.setStarted(atS: win[onset].t)]
        for (k, t) in c.entries.enumerated() { events.append(.rep(count: k + 1, atS: t)) }
        return events
    }

    private func stepCounting(_ pt: Pt) -> [Event] {
        var events = [Event]()
        setPts.append(pt)
        let p = Self.dot(axis, pt.a - axisMean)
        trace.append(RepTracePoint(t: pt.t, v: p))
        let keep = Int(20 * fs)
        if trace.count > keep { trace.removeFirst(trace.count - keep) }
        if counter.feed(p, t: pt.t) {
            // Same leading-transition check as `startSet`, while the set is still young: the gate can fire
            // after only two reps, before there is enough spacing to judge the first one.
            if counter.entries.count <= 4 { counter.dropEarlyLeadingEntries() }
            status.reps = counter.entries.count
            repMarksS = counter.entries
            events.append(.rep(count: status.reps, atS: pt.t))
        }
        traceCenter = counter.center; traceHalfAmplitude = counter.half
        status.periodS = Self.medianPeriod(counter.entries) ?? gatePeriodS

        sinceGuess += 1
        if sinceGuess >= Int(fs) { sinceGuess = 0; refreshGuess() }

        let period = status.periodS ?? gatePeriodS
        let endGap = min(9.0, max(3.5, 2.2 * period))
        if pt.t - counter.lastEntryT > endGap || pt.t - (status.setStartS ?? pt.t) > config.maxSetS {
            events += finishSet()
        } else if counter.entries.count >= 5, Self.intervalCV(counter.entries) > 0.5 {
            events += finishSet()      // clearly not a rhythm: stop (it is discarded by the CV check)
        }
        return events
    }

    private func refreshGuess() {
        guard setPts.count >= Int(2 * fs) else { return }
        let f = Self.computeFeatures(points: setPts, axis: axis, entries: counter.entries, fallbackPeriodS: gatePeriodS)
        status.guess = ExerciseRecognizer.recognize(f, templates: templates)
    }

    private func finishSet() -> [Event] {
        defer {
            status.phase = .idle
            status.reps = 0; status.guess = nil; status.periodS = nil; status.setStartS = nil
            buffer.removeAll(); setPts.removeAll(); sinceEval = 0
            trace.removeAll(); repMarksS.removeAll(); traceCenter = nil; traceHalfAmplitude = nil
        }
        let reps = counter.entries.count
        guard reps >= config.minReps, let first = counter.onsetT,
              Self.intervalCV(counter.entries) <= config.maxRepCV else { return [.setDiscarded(reps: reps)] }
        let period = Self.medianPeriod(counter.entries) ?? gatePeriodS
        let end = counter.lastEntryT + 0.5 * period
        let pts = setPts.filter { $0.t <= end }
        let f = Self.computeFeatures(points: pts.isEmpty ? setPts : pts, axis: axis,
                                     entries: counter.entries, fallbackPeriodS: gatePeriodS)
        let g = ExerciseRecognizer.recognize(f, templates: templates)
        let set = DetectedSet(exercise: g.name, pattern: g.pattern, confidence: g.confidence, source: g.source,
                              reps: reps, startS: first, endS: end, repTimesS: counter.entries, features: f)
        sets.append(set)
        status.lastSetEndS = end
        return [.setEnded(set)]
    }

    // MARK: Rep counter

    /// Hysteresis counter: one rep = one entry into the side opposite to the first side the signal left
    /// the centre band toward. Centre and half-amplitude are re-estimated at every swing.
    struct RepCounter {
        var center: Double, half: Double
        let minGapS: Double
        var side = 0, firstSide = 0
        var entries: [Double] = []
        var onsetT: Double?, onsetIndex: Int?
        private var fed = 0
        private var curExt = 0.0
        private var extMax: Double?, extMin: Double?

        init(center: Double, half: Double, minGapS: Double) {
            self.center = center; self.half = half; self.minGapS = minGapS
        }

        var lastEntryT: Double { entries.last ?? onsetT ?? 0 }

        /// Drop leading entries that come implausibly soon before the next one (see `startSet`). Needs ≥3
        /// entries so a median spacing exists without the first.
        mutating func dropEarlyLeadingEntries() {
            while entries.count >= 3,
                  let m = RepSetEngine.medianPeriod(Array(entries.dropFirst())),
                  entries[1] - entries[0] < 0.85 * m {
                entries.removeFirst()
            }
        }

        /// Returns true when this sample completed a rep.
        mutating func feed(_ p: Double, t: Double) -> Bool {
            defer { fed += 1 }
            let band = 0.3 * half
            let newSide = p > center + band ? 1 : (p < center - band ? -1 : side)
            if side == 0 {
                if newSide != 0 { side = newSide; firstSide = newSide; onsetT = t; onsetIndex = fed; curExt = p }
                return false
            }
            curExt = side > 0 ? max(curExt, p) : min(curExt, p)
            guard newSide != side else { return false }
            if side > 0 { extMax = curExt } else { extMin = curExt }
            if let hi = extMax, let lo = extMin, hi > lo {
                half = 0.6 * half + 0.4 * (hi - lo) / 2
                center = 0.6 * center + 0.4 * (hi + lo) / 2
            }
            side = newSide; curExt = p
            if newSide == -firstSide, t - (entries.last ?? -.infinity) >= minGapS {
                entries.append(t)
                return true
            }
            return false
        }
    }

    // MARK: Gate

    struct Gate {
        var axis: SIMD3<Double>, mean: SIMD3<Double>
        var projection: [Double]
        var center: Double, half: Double
        var periodS: Double, strength: Double
    }

    /// Is this window a periodic movement big enough to be a set? Returns the locked axis and rep signal.
    static func evaluateGate(_ win: [Pt], fs: Double, config: Config) -> Gate? {
        let n = win.count
        guard n >= Int(config.minWindowS * fs), fs > 0 else { return nil }
        let (axis, mean) = principalAxis(win.map { $0.a })
        let p = win.map { dot(axis, $0.a - mean) }
        let sorted = p.sorted()
        let lo = sorted[Int(0.05 * Double(n - 1))], hi = sorted[Int(0.95 * Double(n - 1))]
        guard hi - lo >= config.gateAmplitudeG else { return nil }

        // Linear detrend, then unbiased normalized autocorrelation over lags of 0.5 s … min(5 s, N/2).
        let detr = detrended(p)
        let ac0 = detr.reduce(0) { $0 + $1 * $1 }
        guard ac0 > 1e-9 else { return nil }
        let minLag = max(2, Int((0.5 * fs).rounded()))
        let maxLag = min(Int((5.0 * fs).rounded()), n / 2)
        guard minLag + 2 < maxLag else { return nil }
        var r = [Double](repeating: 0, count: maxLag + 2)
        for lag in (minLag - 1)...(maxLag + 1) where lag < n {
            var s = 0.0
            for i in 0..<(n - lag) { s += detr[i] * detr[i + lag] }
            r[lag] = s / ac0 * Double(n) / Double(n - lag)
        }
        // Interior local maxima that are PROMINENT: a real rep cycle swings through a trough (its
        // autocorrelation goes negative between lag 0 and the first peak); slow random drift has a
        // high autocorrelation at every lag and no such dip, so it is not a rhythm. Then take the best
        // peak and the SMALLEST lag within 85 % of it (the fundamental, not a sub-harmonic).
        var peaks = [(lag: Int, r: Double)]()
        var trough = r[minLag - 1]
        for lag in minLag...maxLag {
            trough = min(trough, r[lag])
            if r[lag] > r[lag - 1], r[lag] >= r[lag + 1], r[lag] - trough >= config.gateProminence, trough <= 0.1 {
                peaks.append((lag, r[lag]))
            }
        }
        guard let best = peaks.max(by: { $0.r < $1.r }), best.r >= config.gateAutocorr,
              let fundamental = peaks.first(where: { $0.r >= 0.85 * best.r }) else { return nil }
        return Gate(axis: axis, mean: mean, projection: p, center: (hi + lo) / 2, half: (hi - lo) / 2,
                    periodS: Double(fundamental.lag) / fs, strength: fundamental.r)
    }

    // MARK: Features

    static func computeFeatures(points: [Pt], axis: SIMD3<Double>, entries: [Double],
                                fallbackPeriodS: Double) -> SetFeatures {
        let n = max(1, points.count)
        let meanA = points.reduce(SIMD3<Double>.zero) { $0 + $1.a } / Double(n)
        let g = unit(meanA) ?? SIMD3(0, 0, 1)

        // Tilt: p90 of the angle between each sample's gravity direction and the set's mean direction.
        var angles = points.compactMap { p -> Double? in
            guard let u = unit(p.a) else { return nil }
            return acos(max(-1, min(1, dot(u, g)))) * 180 / .pi
        }
        angles.sort()
        let tilt = angles.isEmpty ? 0 : angles[min(angles.count - 1, Int(0.9 * Double(angles.count)))]

        let mags = points.map { norm($0.a) }
        let magMean = mags.reduce(0, +) / Double(n)
        let lin = (mags.reduce(0) { $0 + ($1 - magMean) * ($1 - magMean) } / Double(n)).squareRoot()
        let gyro = (points.reduce(0) { $0 + dot($1.w, $1.w) } / Double(n)).squareRoot()

        var rotVert = 0.0
        if gyro > 10 {
            let ra = principalAxisSecondMoment(points.map { $0.w })
            rotVert = abs(dot(ra, g))
        }

        let period = medianPeriod(entries) ?? fallbackPeriodS
        let reg = entries.count >= 3 ? intervalCV(entries) : 0.2
        return SetFeatures(periodS: period, tiltDeg: tilt, axisVerticality: abs(dot(axis, g)),
                           linAccelG: lin, gyroDps: gyro, rotAxisVerticality: rotVert, regularity: reg)
    }

    /// Coefficient of variation (population sd / mean) of the spacing between consecutive rep times.
    /// 0 with fewer than two intervals (nothing to compare).
    static func intervalCV(_ entries: [Double]) -> Double {
        let d = zip(entries.dropFirst(), entries).map { $0 - $1 }
        guard d.count >= 2 else { return 0 }
        let m = d.reduce(0, +) / Double(d.count)
        guard m > 0 else { return .infinity }
        let sd = (d.reduce(0) { $0 + ($1 - m) * ($1 - m) } / Double(d.count)).squareRoot()
        return sd / m
    }

    static func medianPeriod(_ entries: [Double]) -> Double? {
        guard entries.count >= 2 else { return nil }
        let d = zip(entries.dropFirst(), entries).map { $0 - $1 }.sorted()
        return d.count % 2 == 1 ? d[d.count / 2] : (d[d.count / 2 - 1] + d[d.count / 2]) / 2
    }

    // MARK: Small linear algebra

    static func dot(_ a: SIMD3<Double>, _ b: SIMD3<Double>) -> Double { (a * b).sum() }
    static func norm(_ a: SIMD3<Double>) -> Double { dot(a, a).squareRoot() }
    static func unit(_ a: SIMD3<Double>) -> SIMD3<Double>? { let n = norm(a); return n > 1e-9 ? a / n : nil }

    /// Dominant eigenvector (sign fixed so its largest component is positive) of the covariance of `v`,
    /// and the mean of `v`.
    static func principalAxis(_ v: [SIMD3<Double>]) -> (axis: SIMD3<Double>, mean: SIMD3<Double>) {
        let n = Double(max(1, v.count))
        let mean = v.reduce(SIMD3<Double>.zero, +) / n
        return (dominantEigenvector(v.map { $0 - mean }), mean)
    }

    /// Dominant eigenvector of the (uncentred) second-moment matrix — for a rotation axis, where the
    /// mean angular velocity is part of the signal.
    static func principalAxisSecondMoment(_ v: [SIMD3<Double>]) -> SIMD3<Double> { dominantEigenvector(v) }

    private static func dominantEigenvector(_ v: [SIMD3<Double>]) -> SIMD3<Double> {
        var xx = 0.0, xy = 0.0, xz = 0.0, yy = 0.0, yz = 0.0, zz = 0.0
        for p in v {
            xx += p.x * p.x; xy += p.x * p.y; xz += p.x * p.z
            yy += p.y * p.y; yz += p.y * p.z; zz += p.z * p.z
        }
        func mul(_ u: SIMD3<Double>) -> SIMD3<Double> {
            SIMD3(xx * u.x + xy * u.y + xz * u.z, xy * u.x + yy * u.y + yz * u.z, xz * u.x + yz * u.y + zz * u.z)
        }
        // Start from the heaviest column so we are never orthogonal to the dominant direction.
        var u = [SIMD3(xx, xy, xz), SIMD3(xy, yy, yz), SIMD3(xz, yz, zz)].max { norm($0) < norm($1) } ?? SIMD3(0, 0, 1)
        guard let u0 = unit(u) else { return SIMD3(0, 0, 1) }
        u = u0
        for _ in 0..<60 {
            guard let next = unit(mul(u)) else { break }
            u = next
        }
        let big = [abs(u.x), abs(u.y), abs(u.z)].enumerated().max { $0.element < $1.element }!.offset
        return u[big] < 0 ? -u : u
    }

    static func detrended(_ p: [Double]) -> [Double] {
        let n = Double(p.count)
        guard p.count > 2 else { return p }
        let tMean = (n - 1) / 2
        let pMean = p.reduce(0, +) / n
        var num = 0.0, den = 0.0
        for (i, y) in p.enumerated() { let dt = Double(i) - tMean; num += dt * (y - pMean); den += dt * dt }
        let slope = den > 0 ? num / den : 0
        return p.enumerated().map { $1 - pMean - slope * (Double($0) - tMean) }
    }
}
