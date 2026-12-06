import XCTest
import WhoopProtocol
@testable import StrandAnalytics

/// Pins `RepSetEngine` / `ExerciseRecognizer` against SYNTHETIC wrist movements built from the physics
/// the engine reasons about (gravity direction in the sensor frame + gyro + linear acceleration).
///
/// These tests prove the algorithm counts reps, splits sets, ignores rest/walking and separates the
/// movement patterns on clean simulated kinematics. They do NOT prove accuracy on a real strap on a real
/// wrist — that needs recorded hardware data, which this repo does not yet hold for lifting.
final class RepSetEngineTests: XCTestCase {

    // MARK: Synthetic movement generator (100 Hz, deterministic noise)

    private struct Rng {
        var s: UInt64
        mutating func next() -> Double {          // uniform −1…1
            s = s &* 6364136223846793005 &+ 1442695040888963407
            return Double(s >> 11) / Double(1 << 53) * 2 - 1
        }
    }

    private enum Seg {
        case rest(seconds: Double)
        /// Biceps-curl-like: gravity swings through `degrees` in the sensor's y–z plane, gyro about x.
        /// `fade` is the amplitude fraction reached by the last rep (fatigue); `pauseS` is a hold inserted
        /// mid-set after the rep numbered `pauseAfter`.
        /// `jitter` randomises each rep's duration and depth by ±jitter (human variability).
        case curl(reps: Int, periodS: Double, degrees: Double = 100, fade: Double = 1, jitter: Double = 0)
        /// Non-periodic arm wandering: low-passed random orientation + noise (fidgeting, gesturing).
        case fidget(seconds: Double)
        /// Squat-like: small tilt + vertical linear acceleration of a ±`depthM/2` cosine travel.
        case squat(reps: Int, periodS: Double, depthM: Double = 0.5)
        /// Twist-like: rotation about gravity (gyro ∥ gravity) with a little lateral acceleration.
        case twist(reps: Int, periodS: Double)
        /// Walking-like arm swing at a 1.1 s stride.
        case walk(seconds: Double)
    }

    private func simulate(_ segs: [Seg], seed: UInt64 = 7) -> [RawImuSample] {
        var rng = Rng(s: seed)
        var out = [RawImuSample]()
        let dt = 0.01
        func noise(_ amp: Double) -> Double { rng.next() * amp }
        func add(_ n: Int, _ f: (Double) -> (SIMD3<Double>, SIMD3<Double>)) {
            for i in 0..<n {
                let (a, w) = f(Double(i) * dt)
                out.append(RawImuSample(ax: a.x + noise(0.02), ay: a.y + noise(0.02), az: a.z + noise(0.02),
                                        gx: w.x + noise(1.5), gy: w.y + noise(1.5), gz: w.z + noise(1.5)))
            }
        }
        for seg in segs {
            switch seg {
            case .rest(let s):
                add(Int(s / dt)) { _ in (SIMD3(0.05, 0.2, 0.978), .zero) }
            case .curl(let reps, let T, let deg, let fade, let jitter):
                // Per-rep duration and depth, drawn up front so the curve is continuous within a rep.
                var starts = [0.0], durs = [Double](), depth = [Double]()
                for _ in 0..<reps {
                    let d = T * (1 + jitter * rng.next())
                    durs.append(d); depth.append(1 + jitter * rng.next()); starts.append(starts.last! + d)
                }
                let total = starts.last!
                var r = 0
                add(Int(total / dt)) { t in
                    while r + 1 < reps, t >= starts[r + 1] { r += 1 }
                    let amp = deg * .pi / 180 * depth[r] * (1 - (1 - fade) * t / total)
                    let ph = 2 * .pi * (t - starts[r]) / durs[r]
                    let phi = amp * (1 - cos(ph)) / 2
                    let dphi = amp * sin(ph) * (.pi / durs[r])        // rad/s
                    return (SIMD3(0.02, sin(phi), cos(phi)), SIMD3(dphi * 180 / .pi, 0, 0))
                }
            case .fidget(let s):
                var x = SIMD3<Double>(0, 0, 0)
                add(Int(s / dt)) { _ in
                    x = 0.995 * x + SIMD3(rng.next(), rng.next(), rng.next()) * 0.012
                    let a = SIMD3(0.05, 0.2, 0.978) + x
                    return (a, SIMD3(rng.next(), rng.next(), rng.next()) * 25)
                }
            case .squat(let reps, let T, let depth):
                add(Int(Double(reps) * T / dt)) { t in
                    let ph = 2 * .pi * t / T
                    let phi = 12.0 * .pi / 180 * (1 - cos(ph)) / 2
                    let lin = (depth / 2) * pow(2 * .pi / T, 2) * cos(ph) / 9.81
                    return (SIMD3(0.02, sin(phi), cos(phi) + lin), SIMD3(8 * sin(ph), 0, 0))
                }
            case .twist(let reps, let T):
                add(Int(Double(reps) * T / dt)) { t in
                    let ph = 2 * .pi * t / T
                    return (SIMD3(0.18 * sin(ph), 0.02, 0.98), SIMD3(0, 0, 150 * sin(ph)))
                }
            case .walk(let s):
                add(Int(s / dt)) { t in
                    let ph = 2 * .pi * t / 1.1
                    let phi = 25.0 * .pi / 180 * sin(ph)
                    return (SIMD3(0.02, sin(phi), cos(phi) + 0.25 * sin(2 * ph)), SIMD3(60 * cos(ph), 0, 0))
                }
            }
        }
        return out
    }

    /// Feed `samples` to `engine` as one-second frames with consecutive timestamps.
    @discardableResult
    private func feed(_ engine: RepSetEngine, _ samples: [RawImuSample], startTs: Int = 1_000) -> [RepSetEngine.Event] {
        var events = [RepSetEngine.Event]()
        var ts = startTs
        var i = 0
        while i + 100 <= samples.count {
            events += engine.push(Whoop5ImuFrame(baseTs: ts, sampleRateHz: 100, samples: Array(samples[i..<(i + 100)])))
            ts += 1; i += 100
        }
        return events
    }

    // MARK: Rest / non-exercise

    func testRestProducesNothing() {
        let e = RepSetEngine()
        let ev = feed(e, simulate([.rest(seconds: 40)]))
        XCTAssertTrue(e.sets.isEmpty)
        XCTAssertEqual(e.status.phase, .idle)
        XCTAssertTrue(ev.isEmpty)
    }

    func testWalkingIsCardioNotASet() {
        let e = RepSetEngine()
        let ev = feed(e, simulate([.rest(seconds: 6), .walk(seconds: 40), .rest(seconds: 12)]))
        XCTAssertTrue(e.sets.isEmpty, "a 1.1 s arm swing must not become a lifting set")
        XCTAssertTrue(ev.contains(.cardioStarted))
    }

    // MARK: Rep counting

    func testCountsTenCurls() {
        let e = RepSetEngine()
        let ev = feed(e, simulate([.rest(seconds: 5), .curl(reps: 10, periodS: 3), .rest(seconds: 15)]))
        XCTAssertEqual(e.sets.count, 1)
        XCTAssertEqual(e.sets.first?.reps, 10)
        XCTAssertTrue(ev.contains { if case .setStarted = $0 { return true }; return false })
        XCTAssertTrue(ev.contains { if case .setEnded = $0 { return true }; return false })
        XCTAssertEqual(e.status.phase, .idle)
    }

    func testCountsAcrossTempos() {
        for (T, reps) in [(2.0, 12), (3.0, 8), (4.0, 6)] {
            let e = RepSetEngine()
            feed(e, simulate([.rest(seconds: 4), .curl(reps: reps, periodS: T), .rest(seconds: 15)]))
            XCTAssertEqual(e.sets.count, 1, "tempo \(T)s")
            XCTAssertEqual(e.sets.first?.reps, reps, "tempo \(T)s")
        }
    }

    func testSplitsTwoSetsAcrossRest() {
        let e = RepSetEngine()
        feed(e, simulate([.rest(seconds: 4), .curl(reps: 10, periodS: 3), .rest(seconds: 40),
                          .curl(reps: 8, periodS: 3), .rest(seconds: 15)]))
        XCTAssertEqual(e.sets.map(\.reps), [10, 8])
        XCTAssertGreaterThan(e.sets[1].startS, e.sets[0].endS + 30)
    }

    func testCountsLowAmplitudeVerticalReps() {
        let e = RepSetEngine()
        feed(e, simulate([.rest(seconds: 4), .squat(reps: 8, periodS: 3), .rest(seconds: 15)]))
        XCTAssertEqual(e.sets.count, 1)
        XCTAssertEqual(e.sets.first?.reps, 8)
    }

    func testTooFewRepsIsDiscardedNotCounted() {
        let e = RepSetEngine()
        let ev = feed(e, simulate([.rest(seconds: 4), .curl(reps: 2, periodS: 3), .rest(seconds: 20)]))
        XCTAssertTrue(e.sets.isEmpty)
        XCTAssertFalse(ev.contains { if case .setEnded = $0 { return true }; return false })
    }

    func testLiveRepEventsAreMonotonic() {
        let e = RepSetEngine()
        let ev = feed(e, simulate([.rest(seconds: 4), .curl(reps: 9, periodS: 3), .rest(seconds: 15)]))
        let counts = ev.compactMap { ev -> Int? in if case .rep(let c, _) = ev { return c }; return nil }
        XCTAssertEqual(counts, Array(1...9))
    }

    func testCurlCountIsExactAcrossSeedsTemposAndLengths() {
        var n = 0
        for seed in UInt64(1)...6 {
            for (T, reps) in [(2.2, 15), (2.8, 10), (3.5, 7), (4.5, 5)] {
                let e = RepSetEngine()
                feed(e, simulate([.rest(seconds: 5), .curl(reps: reps, periodS: T), .rest(seconds: 18)], seed: seed))
                XCTAssertEqual(e.sets.map(\.reps), [reps], "seed \(seed) tempo \(T)")
                n += 1
            }
        }
        XCTAssertEqual(n, 24)
    }

    func testHumanRepToRepVariabilityStillCountsExactly() {
        for seed in UInt64(1)...10 {
            let e = RepSetEngine()
            feed(e, simulate([.rest(seconds: 5), .curl(reps: 10, periodS: 3, jitter: 0.15), .rest(seconds: 18)], seed: seed))
            XCTAssertEqual(e.sets.map(\.reps), [10], "seed \(seed)")
        }
    }

    func testFatigueShrinkingAmplitudeStillCountsEveryRep() {
        let e = RepSetEngine()
        feed(e, simulate([.rest(seconds: 5), .curl(reps: 12, periodS: 3, fade: 0.55), .rest(seconds: 18)]))
        XCTAssertEqual(e.sets.map(\.reps), [12])
    }

    func testShortPauseInsideASetDoesNotSplitIt() {
        let e = RepSetEngine()
        // 5 reps, a 2 s hold at the bottom, 5 more — one set of 10, not two of 5.
        feed(e, simulate([.rest(seconds: 5), .curl(reps: 5, periodS: 3), .rest(seconds: 2),
                          .curl(reps: 5, periodS: 3), .rest(seconds: 18)]))
        XCTAssertEqual(e.sets.map(\.reps), [10])
    }

    /// Adversarial non-exercise motion: slow, random, low-passed arm wandering (much livelier than a
    /// resting wrist). Rhythm detection on noise cannot be perfect, so this pins a false-positive RATE —
    /// measured at 1 false set in 45 min of this signal — rather than claiming "never".
    func testRandomWanderingRarelyBecomesASet() {
        var falseSets = 0
        for seed in UInt64(1)...30 {
            let e = RepSetEngine()
            feed(e, simulate([.fidget(seconds: 90)], seed: seed))
            falseSets += e.sets.count
        }
        XCTAssertLessThanOrEqual(falseSets, 2, "false sets over 30 × 90 s of wandering")
    }

    func testStillWristNeverBecomesASet() {
        for seed in UInt64(1)...5 {
            let e = RepSetEngine()
            feed(e, simulate([.rest(seconds: 120)], seed: seed))
            XCTAssertTrue(e.sets.isEmpty)
            XCTAssertEqual(e.status.phase, .idle)
        }
    }

    func testRealisticSessionRestFidgetAndThreeExercises() {
        let e = RepSetEngine()
        feed(e, simulate([.fidget(seconds: 20),
                          .curl(reps: 10, periodS: 3), .rest(seconds: 45),
                          .curl(reps: 10, periodS: 3), .fidget(seconds: 30),
                          .squat(reps: 12, periodS: 3), .rest(seconds: 40),
                          .twist(reps: 14, periodS: 2), .fidget(seconds: 20)]))
        XCTAssertEqual(e.sets.map(\.reps), [10, 10, 12, 14])
        XCTAssertEqual(e.sets.map(\.pattern), [.armArc, .armArc, .verticalDrive, .twist])
        XCTAssertEqual(ExerciseBlock.blocks(from: e.sets).map(\.totalReps), [20, 12, 14])
    }

    // MARK: Streaming robustness

    func testGapInTimestampsEndsOpenSet() {
        let e = RepSetEngine()
        let s = simulate([.rest(seconds: 4), .curl(reps: 12, periodS: 3)])
        feed(e, Array(s[0..<(s.count - 600)]))                 // leave the set open (~6 s short)
        XCTAssertEqual(e.status.phase, .counting)
        // A frame 30 s later closes the open set before it is processed.
        let later = simulate([.rest(seconds: 2)])
        e.push(Whoop5ImuFrame(baseTs: 1_000 + 200, sampleRateHz: 100, samples: Array(later[0..<100])))
        XCTAssertEqual(e.status.phase, .idle)
        XCTAssertEqual(e.sets.count, 1)
        XCTAssertGreaterThanOrEqual(e.sets[0].reps, 8)
    }

    func testDuplicateTimestampIsIgnored() {
        let e = RepSetEngine()
        let one = Array(simulate([.rest(seconds: 2)])[0..<100])
        e.push(Whoop5ImuFrame(baseTs: 5, sampleRateHz: 100, samples: one))
        let t = e.nowS
        e.push(Whoop5ImuFrame(baseTs: 5, sampleRateHz: 100, samples: one))
        XCTAssertEqual(e.nowS, t)
    }

    func testResetSessionKeepsTemplates() {
        let e = RepSetEngine()
        feed(e, simulate([.rest(seconds: 4), .curl(reps: 8, periodS: 3), .rest(seconds: 15)]))
        XCTAssertTrue(e.relabel(setId: e.sets[0].id, as: "Biceps curl"))
        e.resetSession()
        XCTAssertTrue(e.sets.isEmpty)
        XCTAssertEqual(e.templates.map(\.name), ["Biceps curl"])
    }

    // MARK: Exercise recognition

    func testBuiltInPatternsSeparateArcVerticalAndTwist() {
        let e = RepSetEngine()
        feed(e, simulate([.rest(seconds: 4),
                          .curl(reps: 8, periodS: 3), .rest(seconds: 30),
                          .squat(reps: 8, periodS: 3), .rest(seconds: 30),
                          .twist(reps: 12, periodS: 2), .rest(seconds: 15)]))
        XCTAssertEqual(e.sets.map(\.pattern), [.armArc, .verticalDrive, .twist])
        XCTAssertTrue(e.sets.allSatisfy { $0.source == .pattern })
    }

    func testTaughtTemplateNamesTheNextMatchingSet() {
        let e = RepSetEngine()
        feed(e, simulate([.rest(seconds: 4), .curl(reps: 8, periodS: 3), .rest(seconds: 15)]))
        XCTAssertEqual(e.sets[0].source, .pattern)
        XCTAssertTrue(e.relabel(setId: e.sets[0].id, as: "Biceps curl"))
        XCTAssertEqual(e.sets[0].exercise, "Biceps curl")

        // Same movement again (different noise) → recognised BY NAME; a squat still is not a curl.
        feed(e, simulate([.rest(seconds: 30), .curl(reps: 10, periodS: 3.2), .rest(seconds: 30),
                          .squat(reps: 8, periodS: 3), .rest(seconds: 15)], seed: 99), startTs: 2_000)
        XCTAssertEqual(e.sets.count, 3)
        XCTAssertEqual(e.sets[1].exercise, "Biceps curl")
        XCTAssertEqual(e.sets[1].source, .taught)
        XCTAssertNotEqual(e.sets[2].exercise, "Biceps curl")
    }

    func testBlocksGroupConsecutiveSameExercise() {
        func mk(_ name: String, _ reps: Int) -> DetectedSet {
            DetectedSet(exercise: name, pattern: .other, confidence: 1, source: .taught, reps: reps,
                        startS: 0, endS: 1, repTimesS: [],
                        features: SetFeatures(periodS: 2, tiltDeg: 0, axisVerticality: 0, linAccelG: 0,
                                              gyroDps: 0, rotAxisVerticality: 0, regularity: 0))
        }
        let blocks = ExerciseBlock.blocks(from: [mk("Squat", 10), mk("Squat", 8), mk("Curl", 12), mk("Squat", 5)])
        XCTAssertEqual(blocks.map(\.name), ["Squat", "Curl", "Squat"])
        XCTAssertEqual(blocks.map(\.totalReps), [18, 12, 5])
        XCTAssertEqual(blocks[0].sets.count, 2)
    }

    func testRelabelRejectsUnknownIdAndBlankName() {
        let e = RepSetEngine()
        XCTAssertFalse(e.relabel(setId: UUID(), as: "Squat"))
        feed(e, simulate([.rest(seconds: 4), .curl(reps: 8, periodS: 3), .rest(seconds: 15)]))
        XCTAssertFalse(e.relabel(setId: e.sets[0].id, as: "   "))
    }

    // MARK: Rep counter unit

    func testRepCounterCountsEntriesIntoTheFarSide() {
        var c = RepSetEngine.RepCounter(center: 0, half: 1, minGapS: 0.5)
        var reps = 0
        for i in 0..<400 {                                   // 4 cycles of a 100-sample sine
            let t = Double(i) / 25
            if c.feed(sin(2 * .pi * Double(i) / 100 + 0.3), t: t) { reps += 1 }
        }
        XCTAssertEqual(reps, 4)
        XCTAssertEqual(c.entries.count, 4)
    }

    func testRepCounterIgnoresWobbleInsideTheBand() {
        var c = RepSetEngine.RepCounter(center: 0, half: 1, minGapS: 0.5)
        for i in 0..<300 { _ = c.feed(0.2 * sin(Double(i) * 0.9), t: Double(i) / 25) }
        XCTAssertTrue(c.entries.isEmpty)
    }

    func testRepCounterDebouncesChatter() {
        var c = RepSetEngine.RepCounter(center: 0, half: 1, minGapS: 0.6)
        var t = 0.0
        for k in 0..<10 {                                     // flips sides every 0.08 s
            _ = c.feed(k % 2 == 0 ? 1 : -1, t: t); t += 0.08
        }
        XCTAssertLessThanOrEqual(c.entries.count, 2)
    }
}
