import XCTest
import WhoopProtocol
@testable import StrandAnalytics

/// Pins the trained model on SYNTHETIC wrist movement: it tells trained movements apart, says "nothing"
/// for rest and unfamiliar motion, and survives a save. It says nothing about accuracy on a real wrist.
final class ExerciseModelTests: XCTestCase {

    private struct Rng {
        var s: UInt64
        mutating func next() -> Double {
            s = s &* 6364136223846793005 &+ 1442695040888963407
            return Double(s >> 11) / Double(1 << 53) * 2 - 1
        }
    }

    /// A rep movement: gravity along `base`, swinging `degrees` toward `swing`, plus `lift` g of
    /// acceleration along gravity.
    private struct Move { var base: SIMD3<Double>; var swing: SIMD3<Double>; var degrees: Double; var lift: Double }
    private let squat = Move(base: SIMD3(0, 0.5, 0.866), swing: SIMD3(0, 0.866, -0.5), degrees: 15, lift: 0.16)
    private let pullUp = Move(base: SIMD3(0, -1, 0), swing: SIMD3(0, 0, 1), degrees: 20, lift: 0.18)
    private let pushUp = Move(base: SIMD3(0, 1, 0), swing: SIMD3(1, 0, 0), degrees: 30, lift: 0.04)

    private func samples(_ m: Move?, seconds: Double, period: Double = 3, seed: UInt64 = 1) -> [RawImuSample] {
        var rng = Rng(s: seed)
        return (0..<Int(seconds * 100)).map { i in
            var a = SIMD3<Double>(0.7, 0.1, 0.7), rate = 0.0
            if let m {
                let ph = 2 * .pi * Double(i) / 100 / period
                let phi = m.degrees * .pi / 180 * (1 - cos(ph)) / 2
                a = (m.base * cos(phi) + m.swing * sin(phi)) * (1 + m.lift * cos(ph))
                rate = m.degrees * sin(ph) * .pi / period
            }
            return RawImuSample(ax: a.x + 0.015 * rng.next(), ay: a.y + 0.015 * rng.next(),
                                az: a.z + 0.015 * rng.next(), gx: rate + rng.next(),
                                gy: rng.next(), gz: rng.next())
        }
    }

    private func windows(_ s: [RawImuSample]) -> [MotionWindow] {
        var w = MotionWindower()
        var out = [MotionWindow]()
        var i = 0
        while i + 100 <= s.count {
            out += w.push(Array(s[i..<(i + 100)]), sampleRateHz: 100, endS: Double(i + 100) / 100)
            i += 100
        }
        return out
    }

    private func trained() -> ExerciseModel {
        var m = ExerciseModel()
        m.add(label: "Squat", windows: windows(samples(squat, seconds: 24)))
        m.add(label: "Pull-up", windows: windows(samples(pullUp, seconds: 24)))
        m.add(label: "Push-up", windows: windows(samples(pushUp, seconds: 24)))
        return m
    }

    private func share(_ m: ExerciseModel, _ w: [MotionWindow], _ label: String?) -> Double {
        Double(w.filter { m.classify($0).label == label }.count) / Double(max(1, w.count))
    }

    func testRecognisesTrainedMovementsAtAnotherTempo() {
        let m = trained()
        for (move, name) in [(squat, "Squat"), (pullUp, "Pull-up"), (pushUp, "Push-up")] {
            let w = windows(samples(move, seconds: 20, period: 3.6, seed: 9))
            XCTAssertGreaterThan(share(m, w, name), 0.9, name)
        }
    }

    func testStillWristIsNothingEvenInAnExercisePosition() {
        let m = trained()
        var hold = pushUp
        hold.degrees = 0; hold.lift = 0
        XCTAssertEqual(share(m, windows(samples(hold, seconds: 12)), nil), 1, accuracy: 1e-9)
    }

    func testUnfamiliarMovementIsNothing() {
        let wave = Move(base: SIMD3(1, 0, 0), swing: SIMD3(0, 0, 1), degrees: 90, lift: 0.3)
        XCTAssertGreaterThan(share(trained(), windows(samples(wave, seconds: 15, period: 1.5)), nil), 0.9)
    }

    func testRecordedNothingWinsOverAnExercise() {
        var m = trained()
        let shuffle = Move(base: squat.base, swing: SIMD3(1, 0, 0), degrees: 25, lift: 0.1)
        m.add(label: ExerciseModel.nothingLabel, windows: windows(samples(shuffle, seconds: 24, period: 1.4)))
        XCTAssertGreaterThan(share(m, windows(samples(shuffle, seconds: 12, period: 1.4, seed: 5)), nil), 0.9)
        XCTAssertEqual(m.exercises, ["Squat", "Pull-up", "Push-up"])
    }

    func testEmptyModelGuessesNothing() {
        XCTAssertEqual(share(ExerciseModel(), windows(samples(squat, seconds: 10)), nil), 1, accuracy: 1e-9)
    }

    func testSetCountsRemoveAndReplaceById() {
        var m = trained()
        let id = UUID()
        let w = windows(samples(squat, seconds: 12))
        XCTAssertTrue(m.add(label: "Squat", windows: w, id: id))
        XCTAssertEqual(m.setCount("Squat"), 2)
        XCTAssertTrue(m.add(label: "Lunge", windows: w, id: id))      // a correction moves the set
        XCTAssertEqual(m.setCount("Squat"), 1)
        XCTAssertEqual(m.setCount("Lunge"), 1)
        m.removeLast("Lunge")
        XCTAssertEqual(m.setCount("Lunge"), 0)
        XCTAssertFalse(m.add(label: "Squat", windows: []))
    }

    func testTrainingWindowsKeepOnlyTheReps() {
        let all = (0..<40).map { MotionWindow(t: Double($0), features: [], still: $0 % 10 == 0) }
        let inSpan = ExerciseModel.trainingWindows(all, spans: [10...20], label: "Squat")
        XCTAssertTrue(inSpan.allSatisfy { $0.t >= 12 && $0.t <= 22 && !$0.still })
        let trimmed = ExerciseModel.trainingWindows(all, spans: [], label: "Squat")
        XCTAssertTrue(trimmed.allSatisfy { $0.t >= 3 && $0.t <= 36 })
        XCTAssertEqual(ExerciseModel.trainingWindows(all, spans: [], label: ExerciseModel.nothingLabel).count, 36)
    }

    func testSurvivesEncoding() throws {
        let m = trained()
        let back = try JSONDecoder().decode(ExerciseModel.self, from: JSONEncoder().encode(m))
        XCTAssertEqual(back, m)
    }

    func testSmootherNeedsAgreementAndMajorityNeedsEnough() {
        var s = GuessSmoother()
        XCTAssertNil(s.push("Squat"))
        XCTAssertNil(s.push("Squat"))
        XCTAssertEqual(s.push("Squat"), "Squat")
        XCTAssertEqual(s.push(nil), "Squat")
        _ = s.push(nil)
        XCTAssertNil(s.push(nil))
        XCTAssertEqual(ExerciseModel.majority(["Squat", "Squat", nil]), "Squat")
        XCTAssertNil(ExerciseModel.majority(["Squat", nil, nil, nil]))
    }
}
