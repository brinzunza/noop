# Motion Lab: live motion graphs, rep counting and exercise detection

Motion Lab streams the strap's raw 100 Hz six-axis IMU (accelerometer + gyroscope), draws it live, and finds
your sets. It is on the macOS sidebar (Body → Motion Lab) and the iOS More tab (Body → Motion Lab).

> **Status: experimental, Apple platforms only.** The detection logic is unit-tested on synthetic movement.
> It has **not** been validated on recorded lifting data from a real strap on a real wrist, and there is no
> Android twin yet (see [Parity](#parity)).

## What you see

- **Live graphs** of the last 10 s of accelerometer (g) and gyroscope (°/s), X/Y/Z.
- **Rep signal**: the one-dimensional signal the counter follows, the band it must cross, and a tick per rep.
- **Live readout**: detected exercise, set number, rep count, seconds per rep, then a rest timer.
- **Session**: sets and reps logged live, totalled per exercise, each set correctable.

## Data path

```
strap ─ BLE ─▶ BLEManager ─▶ LiveMotionStream ─▶ RepSetEngine ─▶ MotionLabView
               (frame loop)   Strand/BLE/          StrandAnalytics   Strand/Screens/
                              graph window         (pure, no BLE)
```

| Piece | File | Notes |
|---|---|---|
| WHOOP 5/MG decoder | `Packages/WhoopProtocol/.../Whoop5RawImu.swift` | existing: 1,244-byte buffer, 100 × 6 samples |
| WHOOP 4.0 decoder | `Packages/WhoopProtocol/.../Whoop4RawImu.swift` | new: type-43, 1,917-byte payload (1,928-byte frame) |
| Start/stop | `BLEManager.startLiveMotion()` / `stopLiveMotion()` | START_RAW_DATA + TOGGLE_IMU_MODE, plus command 63 on a 4.0 |
| Live feed | `Strand/BLE/LiveMotionStream.swift` | rolling window, republishes engine state, persists taught names |
| Engine | `Packages/StrandAnalytics/.../RepSetEngine.swift` | streaming set/rep detection |
| Recogniser | `Packages/StrandAnalytics/.../ExerciseRecognizer.swift` | features and movement patterns (the engine's fallback) |
| Trained model | `Packages/StrandAnalytics/.../ExerciseModel.swift` | sliding windows, k-nearest-neighbour |

The stream is off unless you press Start; when off, the cost on the BLE path is one integer compare per
frame. It stops itself after 90 minutes and when the link drops. Nothing is written to disk except the
training you record (on-device).

## How sets and reps are found

1. Samples are decimated to 25 Hz and lightly smoothed.
2. Every 0.5 s the last ≤10 s of accelerometer data (gravity **included**, because the changing direction
   of gravity is most of a wrist exercise) is projected on its dominant principal axis.
3. A set starts when that signal is ≥0.12 g peak-to-peak and strongly periodic (normalised autocorrelation
   ≥0.75 at 0.5–5 s, and the peak must be preceded by a trough so slow drift doesn't qualify). The window
   that triggered it is replayed so the first reps aren't lost.
4. The axis is locked for the set. A rep is one excursion to the far side of the centre band
   (±0.3 × half-amplitude), debounced, with centre and amplitude re-estimated each swing (handles strap
   drift and fatigue).
5. The set ends when no rep lands for 2.2 × the median period (3.5–9 s). It is kept only if it has ≥3 reps
   and the rep spacing is steady (coefficient of variation ≤0.3).
6. Rhythms with a period under 1.25 s are reported as **cardio** (walking, running, jumping jacks) and are
   not counted as lifting sets.

## Guessing the exercise: train, then guess

`ExerciseModel` (`StrandAnalytics`) learns the wearer's own exercises.

- **Window.** 4 s of IMU every 0.5 s (4 s covers about one rep), reduced to ten numbers: mean gravity
  direction, per-axis accelerometer spread and gyroscope RMS, and the spread of |a|. They are in the sensor
  frame on purpose, so the strap must be worn the same way as when trained.
- **Train.** Tap Train, do a set, tap Done. Windows inside the reps the engine found are kept, which cuts off
  the walk to and from the button. Correcting a finished set's name also trains. Saved on-device in
  `motion-lab-model.json`.
- **Guess.** A 7-nearest-neighbour vote, shown once 3 of the last 5 windows agree.
- **Nothing.** Reported when the wrist is still, when the window is unlike everything trained, or when it is
  closest to windows recorded as "Nothing".

## Sessions: sets and reps

**Start session** logs a workout (`SessionTracker`). The model's window guess decides when a set is happening:
it opens when 3 of 5 windows name an exercise, back-dated 3 s, and closes 8 s after the last one, or when a
different exercise holds for 6 s. Reps are recounted from the whole set on each update (dominant
accelerometer axis, hysteresis counter), so the live number can correct itself by one. Sets under 2 reps are
dropped. The log is in memory only: it is not written to the workout history.

## Known limits

- Validated on simulated kinematics only; real-world rep-count accuracy is unmeasured.
- Rhythm detection on noise is not perfect: on an adversarial slow random-wander signal the engine produced
  1 false set in 45 minutes (a resting wrist is gated out by amplitude and is far quieter).
- Moving into position right before a set can add or hide a rep at the start; the engine trims a leading
  rep that comes implausibly early, but it cannot see intent.
- Exercises whose wrist motion isn't rhythmic (isometric holds, very slow negatives >5 s per rep) aren't
  detected. Walking-pace cardio is reported but not counted as sets.
- WHOOP 4.0 live raw IMU relies on the type-43 stream; its start sequence (commands 81/106 + 63) is the one
  the app already uses, but its 4.0 effect is documented as "not yet confirmed".

## Parity

Per [CONTRIBUTING.md](CONTRIBUTING.md) the analytics are meant to have a Kotlin twin. This change ships the
Swift side only; nothing here is stored in the database or crosses the `.noopbak` boundary, so no stored
value can diverge in the meantime.

## Tests

- `Packages/WhoopProtocol/Tests/WhoopProtocolTests/Whoop4RawImuTests.swift`: offsets, scales, rejection of
  neighbouring frame shapes.
- `Packages/StrandAnalytics/Tests/StrandAnalyticsTests/RepSetEngineTests.swift`: counting across tempos,
  seeds, fatigue, human jitter, mid-set pause, set splitting, walking, rest, fidget rate, taught naming.
- `Packages/StrandAnalytics/Tests/StrandAnalyticsTests/ExerciseRecognizerTests.swift`: pattern rules,
  template matching and learning.
- `Packages/StrandAnalytics/Tests/StrandAnalyticsTests/ExerciseModelTests.swift`: training, guessing, "nothing".
