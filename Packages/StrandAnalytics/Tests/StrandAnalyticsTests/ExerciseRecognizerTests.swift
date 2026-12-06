import XCTest
@testable import StrandAnalytics

/// Pins the pure recognition layer: pattern rules, template distance/matching, and template learning.
final class ExerciseRecognizerTests: XCTestCase {

    private func f(period: Double = 3, tilt: Double = 0, axisV: Double = 0.5, lin: Double = 0.1,
                   gyro: Double = 30, rotV: Double = 0) -> SetFeatures {
        SetFeatures(periodS: period, tiltDeg: tilt, axisVerticality: axisV, linAccelG: lin,
                    gyroDps: gyro, rotAxisVerticality: rotV, regularity: 0.05)
    }

    func testPatternRules() {
        XCTAssertEqual(ExerciseRecognizer.pattern(for: f(period: 0.7, tilt: 20)), .cardio)
        XCTAssertEqual(ExerciseRecognizer.pattern(for: f(tilt: 60, axisV: 0.2)), .armArc)
        XCTAssertEqual(ExerciseRecognizer.pattern(for: f(tilt: 10, axisV: 0.9)), .verticalDrive)
        XCTAssertEqual(ExerciseRecognizer.pattern(for: f(tilt: 5, axisV: 0.2, gyro: 120, rotV: 0.95)), .twist)
        XCTAssertEqual(ExerciseRecognizer.pattern(for: f(tilt: 20, axisV: 0.3)), .other)
    }

    func testNoTemplatesFallsBackToPattern() {
        let g = ExerciseRecognizer.recognize(f(tilt: 60, axisV: 0.2), templates: [])
        XCTAssertEqual(g.source, .pattern)
        XCTAssertEqual(g.pattern, .armArc)
        XCTAssertEqual(g.name, MovementPattern.armArc.displayName)
    }

    func testNearTemplateWinsAndFarTemplateDoesNot() {
        let curl = ExerciseTemplate(name: "Curl", features: f(period: 3, tilt: 60, axisV: 0.2, lin: 0.05, gyro: 80))
        let near = f(period: 3.3, tilt: 55, axisV: 0.25, lin: 0.06, gyro: 85)
        let far = f(period: 3, tilt: 8, axisV: 0.9, lin: 0.15, gyro: 10)

        let a = ExerciseRecognizer.recognize(near, templates: [curl])
        XCTAssertEqual(a.name, "Curl"); XCTAssertEqual(a.source, .taught)
        XCTAssertGreaterThan(a.confidence, 0.5)

        let b = ExerciseRecognizer.recognize(far, templates: [curl])
        XCTAssertEqual(b.source, .pattern)
        XCTAssertEqual(b.pattern, .verticalDrive)
    }

    func testClosestOfSeveralTemplatesWins() {
        let curl = ExerciseTemplate(name: "Curl", features: f(tilt: 60, axisV: 0.2, lin: 0.05, gyro: 80))
        let squat = ExerciseTemplate(name: "Squat", features: f(tilt: 8, axisV: 0.9, lin: 0.15, gyro: 10))
        XCTAssertEqual(ExerciseRecognizer.recognize(f(tilt: 10, axisV: 0.85, lin: 0.14, gyro: 12),
                                                    templates: [curl, squat]).name, "Squat")
    }

    func testTemplateAbsorbIsARunningMean() {
        var t = ExerciseTemplate(name: "Press", features: f(period: 2))
        t.absorb(f(period: 4))
        XCTAssertEqual(t.count, 2)
        XCTAssertEqual(t.centroid[0], 3, accuracy: 1e-9)
    }

    func testTaughtLiftCannotSwallowACardioRate() {
        let squat = ExerciseTemplate(name: "Squat", features: f(period: 3, tilt: 8, axisV: 0.9))
        let g = ExerciseRecognizer.recognize(f(period: 0.8, tilt: 8, axisV: 0.9), templates: [squat])
        XCTAssertEqual(g.pattern, .cardio)
        XCTAssertEqual(g.source, .pattern)
    }

    func testDistanceIsZeroForIdenticalAndSymmetricInPeriodRatio() {
        let base = f(period: 2)
        XCTAssertEqual(ExerciseRecognizer.distance(base, ExerciseTemplate(name: "x", features: base)), 0, accuracy: 1e-12)
        // Log-period: 2 s vs 4 s is as far as 3 s vs 6 s.
        let d1 = ExerciseRecognizer.distance(f(period: 2), ExerciseTemplate(name: "x", features: f(period: 4)))
        let d2 = ExerciseRecognizer.distance(f(period: 3), ExerciseTemplate(name: "x", features: f(period: 6)))
        XCTAssertEqual(d1, d2, accuracy: 1e-9)
    }
}
