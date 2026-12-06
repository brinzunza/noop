import Foundation

// ExerciseRecognizer.swift — "what exercise was that set?" from a single wrist-worn IMU.
//
// HONEST SCOPE. One strap on one wrist cannot, from physics alone, tell a squat from an overhead press
// (in both the wrist travels up and down along gravity). What it CAN measure without knowing how the
// strap is oriented on the arm are a few orientation-invariant features of the movement (SetFeatures).
// Recognition therefore has two tiers:
//
//   1. TAUGHT templates (preferred). The user names a set once ("Squat"); its feature vector becomes a
//      template, and later sets are matched to the nearest template by normalized distance. This is what
//      actually separates squat / press / push-up for that wearer.
//   2. A built-in MOVEMENT PATTERN (fallback, `MovementPattern`). Coarse physical classes that the
//      features do separate — an arm arc (curl / raise), a vertical drive (press / squat / push-up), a
//      twist, a fast cardio rhythm — named for what they are, not claimed as a specific lift.
//
// Everything here is deterministic and pure (no I/O); persistence of templates is the caller's job. The
// pattern thresholds are kinematic reasoning, NOT fitted to a labelled dataset — they are constants in
// `PatternRules` so a future dataset can retune them in one place.

/// Orientation-invariant description of one set of reps.
public struct SetFeatures: Equatable, Codable, Sendable {
    /// Median time between reps, seconds.
    public var periodS: Double
    /// 90th-percentile angle the gravity direction swings away from its mean over the set, degrees.
    /// Large = the wrist rotates (curl, lateral raise); small = it translates (squat, press, push-up).
    public var tiltDeg: Double
    /// |cos| of the angle between the dominant motion axis and the mean gravity direction (0…1).
    /// ≈1 = the movement runs along gravity (vertical drive); ≈0 = across it (an arc).
    public var axisVerticality: Double
    /// RMS of the accelerometer magnitude's departure from its mean, in g. Rotating gravity does not
    /// change |a|, so this isolates real (linear) acceleration.
    public var linAccelG: Double
    /// RMS gyroscope magnitude, °/s.
    public var gyroDps: Double
    /// |cos| between the dominant rotation axis and mean gravity (0…1; 0 when there is no rotation).
    /// ≈1 = twisting about the vertical (Russian twist, wood-chop).
    public var rotAxisVerticality: Double
    /// Coefficient of variation of the rep period (0 = metronome).
    public var regularity: Double

    public init(periodS: Double, tiltDeg: Double, axisVerticality: Double, linAccelG: Double,
                gyroDps: Double, rotAxisVerticality: Double, regularity: Double) {
        self.periodS = periodS; self.tiltDeg = tiltDeg; self.axisVerticality = axisVerticality
        self.linAccelG = linAccelG; self.gyroDps = gyroDps
        self.rotAxisVerticality = rotAxisVerticality; self.regularity = regularity
    }

    /// The six numbers a template is matched on (regularity is reported but is a poor discriminator).
    var vector: [Double] { [periodS, tiltDeg, axisVerticality, linAccelG, gyroDps, rotAxisVerticality] }
}

/// A coarse physical movement class — what the features can separate without being taught.
public enum MovementPattern: String, Codable, Sendable, CaseIterable {
    /// The wrist swings through an arc (biceps curl, lateral / front raise, row).
    case armArc
    /// The wrist travels along gravity (overhead press, squat, push-up, deadlift).
    case verticalDrive
    /// Rotation about a vertical axis (Russian twist, wood-chop).
    case twist
    /// A fast, steady rhythm (walking, running, jumping jacks) — not counted as a lifting set.
    case cardio
    case other

    public var displayName: String {
        switch self {
        case .armArc:        return "Arm arc (curl / raise)"
        case .verticalDrive: return "Vertical drive (press / squat / push-up)"
        case .twist:         return "Twist"
        case .cardio:        return "Cardio rhythm"
        case .other:         return "Other movement"
        }
    }
}

/// Tunable thresholds for the built-in pattern rules. Kinematic reasoning, not fitted — see file header.
public enum PatternRules {
    public static let cardioMaxPeriodS = 1.25
    public static let twistMinRotAxisVerticality = 0.75
    public static let twistMinGyroDps = 60.0
    public static let armArcMinTiltDeg = 35.0
    public static let armArcMaxAxisVerticality = 0.6
    public static let verticalMinAxisVerticality = 0.4
    public static let verticalMaxTiltDeg = 35.0
}

/// A user-taught exercise: the running mean of the feature vectors of sets the user named.
public struct ExerciseTemplate: Equatable, Codable, Sendable, Identifiable {
    public var id: String { name.lowercased() }
    public var name: String
    /// Mean of `SetFeatures.vector` over `count` sets.
    public var centroid: [Double]
    public var count: Int

    /// The centroid as a feature set (regularity is not part of the match and is reported as 0).
    var features: SetFeatures {
        let c = centroid.count == 6 ? centroid : [Double](repeating: 0, count: 6)
        return SetFeatures(periodS: c[0], tiltDeg: c[1], axisVerticality: c[2], linAccelG: c[3],
                           gyroDps: c[4], rotAxisVerticality: c[5], regularity: 0)
    }

    public init(name: String, features: SetFeatures) {
        self.name = name; self.centroid = features.vector; self.count = 1
    }

    /// Fold one more labelled set into the running mean.
    public mutating func absorb(_ f: SetFeatures) {
        let v = f.vector
        guard v.count == centroid.count else { return }
        let n = Double(count)
        for i in 0..<v.count { centroid[i] = (centroid[i] * n + v[i]) / (n + 1) }
        count += 1
    }
}

/// The recogniser's answer for one set.
public struct ExerciseGuess: Equatable, Codable, Sendable {
    public enum Source: String, Codable, Sendable { case taught, pattern }
    public var name: String
    public var pattern: MovementPattern
    /// 0…1. For a taught match this falls with distance from the template; for a pattern it is how far
    /// inside the rule the features sit (capped — a rule is never "certain").
    public var confidence: Double
    public var source: Source
}

public enum ExerciseRecognizer {

    /// A set is matched to a taught template when its normalized RMS distance is below this.
    public static let matchThreshold = 0.9

    /// Per-feature scales that make the six dimensions comparable (≈ one "typical wobble" each).
    /// The period is compared on a log scale so 2 s vs 3 s weighs like 4 s vs 6 s.
    static func normalized(_ v: [Double]) -> [Double] {
        guard v.count == 6 else { return v }
        return [log(max(v[0], 0.2)) / 0.35, v[1] / 30, v[2] / 0.30, v[3] / 0.12, v[4] / 70, v[5] / 0.30]
    }

    /// RMS distance between a feature vector and a template centroid, in normalized units.
    public static func distance(_ f: SetFeatures, _ t: ExerciseTemplate) -> Double {
        let a = normalized(f.vector), b = normalized(t.centroid)
        guard a.count == b.count, !a.isEmpty else { return .infinity }
        var s = 0.0
        for i in 0..<a.count { let d = a[i] - b[i]; s += d * d }
        return (s / Double(a.count)).squareRoot()
    }

    /// The built-in pattern for `f`.
    public static func pattern(for f: SetFeatures) -> MovementPattern {
        if f.periodS < PatternRules.cardioMaxPeriodS { return .cardio }
        if f.rotAxisVerticality > PatternRules.twistMinRotAxisVerticality,
           f.gyroDps > PatternRules.twistMinGyroDps { return .twist }
        if f.tiltDeg >= PatternRules.armArcMinTiltDeg,
           f.axisVerticality < PatternRules.armArcMaxAxisVerticality { return .armArc }
        if f.axisVerticality >= PatternRules.verticalMinAxisVerticality,
           f.tiltDeg < PatternRules.verticalMaxTiltDeg { return .verticalDrive }
        return .other
    }

    /// Recognise `f` against the taught `templates`, falling back to the built-in pattern.
    public static func recognize(_ f: SetFeatures, templates: [ExerciseTemplate]) -> ExerciseGuess {
        let pat = pattern(for: f)
        var best: (t: ExerciseTemplate, d: Double)?
        for t in templates {
            let d = distance(f, t)
            if best == nil || d < best!.d { best = (t, d) }
        }
        // A template only claims a set whose movement pattern agrees with the template's own (so a taught
        // "Biceps curl" cannot swallow a squat that merely sits within the distance threshold, and a
        // taught "Squat" cannot swallow a 0.7 s walking gait). `.other` is compatible with anything.
        if let b = best, b.d < matchThreshold, compatible(b.t, with: pat) {
            let conf = max(0.3, min(0.98, 1 - b.d / matchThreshold * 0.7))
            return ExerciseGuess(name: b.t.name, pattern: pat, confidence: conf, source: .taught)
        }
        let conf: Double
        switch pat {
        case .other: conf = 0.25
        case .cardio: conf = 0.6
        default: conf = 0.5
        }
        return ExerciseGuess(name: pat.displayName, pattern: pat, confidence: conf, source: .pattern)
    }

    private static func compatible(_ t: ExerciseTemplate, with pat: MovementPattern) -> Bool {
        let tp = pattern(for: t.features)
        if (tp == .cardio) != (pat == .cardio) { return false }
        return tp == pat || tp == .other || pat == .other
    }
}
