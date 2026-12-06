import XCTest
@testable import WhoopProtocol

/// Pins `Whoop4RawImu.decode` — the WHOOP 4.0 type-43, 1,917-byte-payload realtime IMU record — against
/// the documented column offsets and scales, and pins that it rejects every neighbouring frame shape.
final class Whoop4RawImuTests: XCTestCase {

    private func putU16(_ f: inout [UInt8], _ o: Int, _ v: Int) {
        f[o] = UInt8(v & 0xFF); f[o + 1] = UInt8((v >> 8) & 0xFF)
    }
    private func putI16(_ f: inout [UInt8], _ o: Int, _ v: Int) { putU16(&f, o, v < 0 ? v + 65536 : v) }

    /// A structurally valid IMU frame with one known accel + gyro sample at index `i`.
    private func syntheticFrame(i: Int, axLSB: Int = 0, azLSB: Int = 0, gyLSB: Int = 0, ts: UInt32 = 1_700_000_000) -> [UInt8] {
        var f = [UInt8](repeating: 0, count: Whoop4RawImu.frameLength)
        f[0] = 0xAA
        putU16(&f, 1, Whoop4RawImu.declaredLength)
        f[4] = Whoop4RawImu.packetType
        for k in 0..<4 { f[15 + k] = UInt8((ts >> (8 * UInt32(k))) & 0xFF) }
        putI16(&f, 89 + 2 * i, axLSB)
        putI16(&f, 489 + 2 * i, azLSB)
        putI16(&f, 892 + 2 * i, gyLSB)
        return f
    }

    func testDecodesKnownSamplesAtDocumentedOffsetsAndScales() throws {
        // ax = +4096 LSB → +1 g; az = −2048 → −0.5 g; gy = 164 LSB → 164·2000/32768 ≈ 10.01 °/s.
        let f = syntheticFrame(i: 7, axLSB: 4096, azLSB: -2048, gyLSB: 164)
        let frame = try XCTUnwrap(Whoop4RawImu.decode(f))
        XCTAssertEqual(frame.samples.count, 100)
        XCTAssertEqual(frame.sampleRateHz, 100)
        XCTAssertEqual(frame.baseTs, 1_700_000_000)
        XCTAssertEqual(frame.samples[7].ax, 1.0, accuracy: 1e-9)
        XCTAssertEqual(frame.samples[7].az, -0.5, accuracy: 1e-9)
        XCTAssertEqual(frame.samples[7].gy, 164.0 * 2000.0 / 32768.0, accuracy: 1e-9)
        XCTAssertEqual(frame.samples[7].ay, 0, accuracy: 1e-9)
        XCTAssertEqual(frame.samples[6].ax, 0, accuracy: 1e-9)   // neighbours untouched
        XCTAssertEqual(frame.samples[8].az, 0, accuracy: 1e-9)
    }

    func testRejectsNeighbouringShapes() {
        let good = syntheticFrame(i: 0)
        XCTAssertNotNil(Whoop4RawImu.decode(good))

        var wrongType = good; wrongType[4] = 47
        XCTAssertNil(Whoop4RawImu.decode(wrongType))

        var wrongStart = good; wrongStart[0] = 0xAB
        XCTAssertNil(Whoop4RawImu.decode(wrongStart))

        var wrongDeclared = good; putU16(&wrongDeclared, 1, 1932)   // the 1,921-byte optical variant
        XCTAssertNil(Whoop4RawImu.decode(wrongDeclared))

        XCTAssertNil(Whoop4RawImu.decode(Array(good.dropLast())))
        XCTAssertNil(Whoop4RawImu.decode(good + [0]))
        XCTAssertNil(Whoop4RawImu.decode([]))
    }

    func testFamilyAgnosticDecoderRoutesByLengthOnly() {
        XCTAssertNotNil(RawImuDecoder.decode(syntheticFrame(i: 0)))
        XCTAssertNil(RawImuDecoder.decode([UInt8](repeating: 0, count: 1000)))
        // A zero-filled 1,244-byte buffer has no valid in-packet sample counts → the 5/MG decoder refuses it.
        XCTAssertNil(RawImuDecoder.decode([UInt8](repeating: 0, count: Whoop5RawImu.bufferLength)))
    }
}
