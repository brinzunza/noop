import XCTest
import WhoopProtocol
@testable import StrandAnalytics

/// Pins the session log on SYNTHETIC workouts with known sets and reps, run through the real windower and
/// model. It says nothing about accuracy on a real wrist.
final class SessionTrackerTests: XCTestCase {

    private enum Kind { case rest, squat, pushUp }
    private struct Part { var kind: Kind; var seconds: Double; var period = 3.0 }

    private func samples(_ parts: [Part], seed: Int = 1) -> [RawImuSample] {
        var out = [RawImuSample]()
        var k = seed
        for part in parts {
            for i in 0..<Int((part.seconds * 100).rounded()) {
                k = (k &* 1103515245 &+ 12345) & 0x7fffffff
                let n = Double(k % 1000 - 500) / 40_000
                let ph = 2 * Double.pi * Double(i) / 100 / part.period
                let c = (1 - cos(ph)) / 2
                switch part.kind {
                case .squat:
                    out.append(RawImuSample(ax: n, ay: 0.5 + 0.2 * c, az: 0.866 + 0.16 * cos(ph) - 0.1 * c + n,
                                            gx: 15 * sin(ph), gy: n, gz: n))
                case .pushUp:
                    out.append(RawImuSample(ax: 0.5 * c + n, ay: 1 - 0.13 * c, az: n, gx: n, gy: n, gz: 30 * sin(ph)))
                case .rest:
                    out.append(RawImuSample(ax: 0.7 + n, ay: 0.1, az: 0.7 + n, gx: n, gy: n, gz: n))
                }
            }
        }
        return out
    }

    private func run(_ s: [RawImuSample], model: ExerciseModel) -> SessionTracker {
        var w = MotionWindower()
        var t = SessionTracker()
        var i = 0
        while i + 100 <= s.count {
            let frame = Array(s[i..<(i + 100)])
            let end = Double(i + 100) / 100
            t.push(samples: frame, sampleRateHz: 100, endS: end)
            for window in w.push(frame, sampleRateHz: 100, endS: end) {
                t.push(window: window, label: model.classify(window).label)
            }
            i += 100
        }
        return t
    }

    private func model() -> ExerciseModel {
        var m = ExerciseModel()
        for (kind, name) in [(Kind.squat, "Squat"), (Kind.pushUp, "Push-up")] {
            var w = MotionWindower()
            let s = samples([Part(kind: kind, seconds: 30)], seed: 7)
            var windows = [MotionWindow]()
            for i in 0..<30 {
                windows += w.push(Array(s[(i * 100)..<((i + 1) * 100)]), sampleRateHz: 100, endS: Double(i + 1))
            }
            m.add(label: name, windows: windows)
        }
        return m
    }

    private func assertSets(_ t: SessionTracker, _ expected: [(String, Int)], file: StaticString = #file, line: UInt = #line) {
        XCTAssertEqual(t.sets.map(\.exercise), expected.map(\.0), file: file, line: line)
        for (got, want) in zip(t.sets, expected) {
            XCTAssertLessThanOrEqual(abs(got.reps - want.1), 1, "\(got.exercise): \(got.reps) vs \(want.1)",
                                     file: file, line: line)
        }
    }

    func testLogsEachSetWithItsReps() {
        let s = samples([Part(kind: .rest, seconds: 10),
                         Part(kind: .squat, seconds: 30), Part(kind: .rest, seconds: 30),
                         Part(kind: .squat, seconds: 24), Part(kind: .rest, seconds: 30),
                         Part(kind: .pushUp, seconds: 31.2, period: 2.6), Part(kind: .rest, seconds: 20)])
        let t = run(s, model: model())
        assertSets(t, [("Squat", 10), ("Squat", 8), ("Push-up", 12)])
        XCTAssertNil(t.current)
    }

    func testShortPauseStaysOneSet() {
        let s = samples([Part(kind: .rest, seconds: 8), Part(kind: .squat, seconds: 15),
                         Part(kind: .rest, seconds: 5), Part(kind: .squat, seconds: 15),
                         Part(kind: .rest, seconds: 20)])
        assertSets(run(s, model: model()), [("Squat", 10)])
    }

    func testBackToBackExercisesSplit() {
        let s = samples([Part(kind: .rest, seconds: 8), Part(kind: .squat, seconds: 30),
                         Part(kind: .pushUp, seconds: 30), Part(kind: .rest, seconds: 20)])
        XCTAssertEqual(run(s, model: model()).sets.map(\.exercise), ["Squat", "Push-up"])
    }

    func testRestLogsNothingAndAnOpenSetCountsLive() {
        XCTAssertTrue(run(samples([Part(kind: .rest, seconds: 60)]), model: model()).sets.isEmpty)
        var t = run(samples([Part(kind: .rest, seconds: 8), Part(kind: .squat, seconds: 18)]), model: model())
        XCTAssertEqual(t.current?.exercise, "Squat")
        XCTAssertLessThanOrEqual(abs((t.current?.reps ?? 0) - 6), 1)
        t.finish()
        XCTAssertNil(t.current)
        XCTAssertEqual(t.sets.count, 1)
        t.rename(t.sets[0].id, to: "Lunge")
        XCTAssertEqual(t.sets[0].exercise, "Lunge")
        t.delete(t.sets[0].id)
        XCTAssertTrue(t.sets.isEmpty)
    }
}
