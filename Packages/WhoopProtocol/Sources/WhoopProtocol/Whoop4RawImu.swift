import Foundation

// Whoop4RawImu.swift — decoder for the WHOOP 4.0 realtime raw 6-axis IMU record (type 43, the
// 1,917-byte-payload variant that `START_RAW_DATA` + `TOGGLE_IMU_MODE` produce).
//
// The layout is the one `docs/PROTOCOL_SENSORS.md` ("WHOOP 4 realtime raw layouts (type 43)") documents
// and `whoop_protocol.json` already carries as the `1917` variant: 100 signed-i16 LE samples per axis,
// COLUMNAR (all ax, then ay, then az; likewise the gyro), about one record per second.
//
// Frame (the reassembled WHOOP 4 frame; offsets are FRAME-absolute):
//   [0]      0xAA
//   [1..2]   declared length u16 LE = payload (1,917) + 7 = 1,924;  total frame = declared + 4 = 1,928
//   [4]      packet type = 43 (REALTIME_RAW_DATA)
//   @15  u32 LE   strap unix seconds for this record
//   @89 / @289 / @489     accelerometer X / Y / Z, 100 × i16     scale 1/4096 g per LSB
//   @692 / @892 / @1092   gyroscope X / Y / Z,     100 × i16     scale 2000/32768 (°/s) per LSB
//
// The two scales are the documented, capture-backed interpretations (gravity-sphere fit, and bounded
// 720° rotations) — "commonly applied interpretations, not confirmed device parameters". This decoder
// gates on the exact total length, the declared-length word, the 0xAA start byte and the type byte, so
// it cannot fire on a same-type frame of another layout (e.g. the 1,921-byte optical variant). It does
// NOT verify the CRCs: the live path has already run `verifyFrame`, and a one-second graph sample is
// not a place to re-derive an integrity verdict. Pure/deterministic; no I/O. Shares `RawImuSample` /
// `Whoop5ImuFrame` with the 5/MG decoder so every downstream consumer takes one shape.

public enum Whoop4RawImu {

    /// Total reassembled frame length of the IMU record (declared 1,924 + 4).
    public static let frameLength = 1928
    public static let declaredLength = 1924
    public static let sampleCount = 100
    public static let packetType: UInt8 = 43
    public static let accelScale = 1.0 / 4096.0
    public static let gyroScale = 2000.0 / 32768.0

    static let tsOff = 15
    static let axOff = 89, ayOff = 289, azOff = 489
    static let gxOff = 692, gyOff = 892, gzOff = 1092

    /// Decode a WHOOP 4 realtime raw IMU frame, or nil if `f` is not one.
    public static func decode(_ f: [UInt8]) -> Whoop5ImuFrame? {
        guard isImuFrame(f) else { return nil }
        let baseTs = Int(u32(f, tsOff))
        var samples = [RawImuSample]()
        samples.reserveCapacity(sampleCount)
        for i in 0..<sampleCount {
            let o = 2 * i
            samples.append(RawImuSample(
                ax: Double(i16(f, axOff + o)) * accelScale,
                ay: Double(i16(f, ayOff + o)) * accelScale,
                az: Double(i16(f, azOff + o)) * accelScale,
                gx: Double(i16(f, gxOff + o)) * gyroScale,
                gy: Double(i16(f, gyOff + o)) * gyroScale,
                gz: Double(i16(f, gzOff + o)) * gyroScale))
        }
        return Whoop5ImuFrame(baseTs: baseTs, sampleRateHz: sampleCount, samples: samples)
    }

    /// True iff `f` has the exact shape of the 1,917-byte-payload IMU record.
    public static func isImuFrame(_ f: [UInt8]) -> Bool {
        guard f.count == frameLength, f[0] == 0xAA, f[4] == packetType,
              u16(f, 1) == declaredLength,
              gzOff + 2 * sampleCount <= f.count else { return false }
        return true
    }

    static func u16(_ f: [UInt8], _ o: Int) -> Int { Int(f[o]) | (Int(f[o + 1]) << 8) }
    static func u32(_ f: [UInt8], _ o: Int) -> UInt32 {
        UInt32(f[o]) | (UInt32(f[o + 1]) << 8) | (UInt32(f[o + 2]) << 16) | (UInt32(f[o + 3]) << 24)
    }
    static func i16(_ f: [UInt8], _ o: Int) -> Int { let v = u16(f, o); return v >= 32768 ? v - 65536 : v }
}

/// Family-agnostic entry point for a live raw-IMU frame: tries the 5/MG 1,244-byte buffer, then the
/// WHOOP 4 1,928-byte record. Both are exact-length gated, so a frame of any other size costs one
/// integer compare and returns nil.
public enum RawImuDecoder {
    public static func decode(_ frame: [UInt8]) -> Whoop5ImuFrame? {
        switch frame.count {
        case Whoop5RawImu.bufferLength: return Whoop5RawImu.decode(frame)
        case Whoop4RawImu.frameLength:  return Whoop4RawImu.decode(frame)
        default:                        return nil
        }
    }
}
