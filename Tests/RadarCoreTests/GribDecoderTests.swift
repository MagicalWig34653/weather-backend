import Foundation
import Testing
@testable import RadarCore

private func sample(_ name: String) throws -> [UInt8] {
    [UInt8](try Data(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/grib/icon-d2-20261207T0300Z-\(name).grib2")))
}

@Suite("GRIB2 decoder")
struct GribDecoderTests {
    private func values() -> [Float?] {
        var out: [Float?] = []
        for i in 0..<100 {
            let value: Float = 270 + Float(i) * 0.5
            out.append(i == 5 || i == 11 ? nil : value)
        }
        return out
    }

    @Test func decodesBitmapValuesAndHeader() throws {
        let m = try GribDecoder.decode(GribBuilder().build(values()))
        #expect(m.gridUUID == [UInt8](repeating: 7, count: 16) && m.values.count == 100)
        #expect(m.referenceTime == TimeUtil.fromID("20261108T0600Z") && m.forecastMinutes == 720 && m.category == 0 && m.number == 0)
        for (i, v) in values().enumerated() {
            if let v { #expect(abs(m.values[i] - v) < 0.01) } else { #expect(m.values[i].isNaN) }
        }
    }

    @Test func forecastTimeInHoursAndScaleFactors() throws {
        var b = GribBuilder(); b.unit = 1; b.forecast = 5; b.d = 1; b.e = -4
        let m = try GribDecoder.decode(b.build((0..<12).map { Float(27 + $0) }))
        #expect(m.forecastMinutes == 300)
        #expect(abs(m.values[3] - 30) < 0.1 && abs(m.values[11] - 38) < 0.1)
    }

    @Test func withoutBitmapAndOtherBitWidths() throws {
        for bits in [8, 12, 16, 24] {
            var b = GribBuilder(); b.bits = bits; b.e = bits == 8 ? 0 : -3; b.useBitmap = bits != 16
            let step: Float = bits == 8 ? 10 : 1.5
            let source: [Float?] = (0..<12).map { Float($0) * step }
            let m = try GribDecoder.decode(b.build(source))
            for i in 0..<12 { #expect(abs(m.values[i] - source[i]!) < 0.2, "bits \(bits), value \(i)") }
        }
    }

    @Test func rejectsTheOldLayoutAndUnknownTemplates() {
        var b = GribBuilder(); b.gridTemplate = 0
        #expect(throws: GribError.unsupported("grid template 3.0")) { try GribDecoder.decode(b.build(values())) }
        b = GribBuilder(); b.packingTemplate = 0
        #expect(throws: GribError.unsupported("packing template 5.0")) { try GribDecoder.decode(b.build(values())) }
        b = GribBuilder(); b.unit = 11
        #expect(throws: GribError.unsupported("forecast time unit 11")) { try GribDecoder.decode(b.build(values())) }
    }

    @Test func rejectsTruncatedAndForeignData() throws {
        var b = GribBuilder(); b.truncate = 30
        #expect(throws: GribError.self) { try GribDecoder.decode(b.build(values())) }
        let whole = GribBuilder().build(values())
        for cut in [0, 3, 16, 40, whole.count / 2] {
            #expect(throws: GribError.self) { try GribDecoder.decode(Array(whole.prefix(cut))) }
        }
        #expect(throws: GribError.self) { try GribDecoder.decode(Array("<html>404 not found</html>".utf8)) }
        var edition1 = whole; edition1[7] = 1
        #expect(throws: GribError.unsupported("GRIB edition 1")) { try GribDecoder.decode(edition1) }
        // a CCSDS stream that ends early: message length and section 7 length are consistent, the packed data is not
        let real = try sample("T_2M-PT000H00M")
        var pos = 16
        while real[pos + 4] != 7 { pos += real[pos..<pos + 4].reduce(0) { $0 << 8 | Int($1) } }
        var short = Array(real[0..<pos + 1005]) + Array("7777".utf8)
        for i in 0..<4 { short[pos + i] = UInt8(truncatingIfNeeded: 1005 >> (8 * (3 - i))) }
        for i in 0..<8 { short[8 + i] = UInt8(truncatingIfNeeded: short.count >> (8 * (7 - i))) }
        #expect(throws: GribError.self) { try GribDecoder.decode(short) }
    }

    /// The real DWD files (run 2026-12-07 03 UTC, hour 0). Expected numbers come from an independent decode with ecCodes (python).
    @Test func realDwdFilesMatchEcCodes() throws {
        let t = try GribDecoder.decode(try sample("T_2M-PT000H00M"))
        #expect(t.values.count == 542_040 && t.category == 0 && t.number == 0 && t.forecastMinutes == 0)
        #expect(t.referenceTime == TimeUtil.fromID("20261207T0300Z"))
        let valid = t.values.filter { !$0.isNaN }
        #expect(valid.count == 525_072 && abs(valid.min()! - 260.6223) < 0.001 && abs(valid.max()! - 287.6799) < 0.001)
        var sum: Double = 0
        for value in valid { sum += Double(value) }
        let mean: Double = sum / Double(valid.count)
        #expect(abs(mean - 274.7266) < 0.001)
        #expect(t.values[0].isNaN && t.values[1000].isNaN)
        #expect(abs(t.values[100_000] - 282.5768) < 0.001 && abs(t.values[300_000] - 268.5300) < 0.001 && abs(t.values[541_999] - 265.1932) < 0.001)

        let lat = try GribDecoder.decode(try sample("CLAT")), lon = try GribDecoder.decode(try sample("CLON"))
        #expect(lat.gridUUID == t.gridUUID && lon.gridUUID == t.gridUUID && lat.values.count == 542_040 && lon.values.count == 542_040)
        #expect(abs(lat.values[100_000] - 55.7259) < 0.001 && abs(lon.values[100_000] + 0.0777) < 0.001)
        #expect(abs(lat.values[300_000] - 48.3548) < 0.001 && abs(lon.values[300_000] - 12.9453) < 0.001)
    }

    /// Resampling of the real field onto the 0.02 degree grid: coverage like the former regular-lat-lon product (754 862 of 906 390
    /// points) and every covered point close to the value of the nearest cell, found here by brute force.
    @Test func realFieldLandsOnTheRegularGrid() throws {
        let t = try GribDecoder.decode(try sample("T_2M-PT000H00M"))
        let lat = try GribDecoder.decode(try sample("CLAT")).values, lon = try GribDecoder.decode(try sample("CLON")).values
        let field = try IconLookup(latitudes: lat, longitudes: lon, target: .iconD2).resample(t)
        #expect(field.values.count == 906_390 && field.validCount > 720_000 && field.validCount < 790_000, "\(field.validCount)")
        // Hamburg, Frankfurt, Munich, Zugspitze
        for (y, x) in [(53.55, 9.99), (50.11, 8.68), (48.14, 11.58), (47.42, 10.98)] {
            let j = Int(((y - 43.18) / 0.02).rounded()), i = Int(((x + 3.94) / 0.02).rounded())
            let py = Float(43.18 + Double(j) * 0.02), px = Float(-3.94 + Double(i) * 0.02), k = Float(cos(y * .pi / 180))
            var best = 0, distance = Float.infinity
            for c in 0..<lat.count {
                let dy: Float = lat[c] - py, dx: Float = (lon[c] - px) * k
                let d: Float = dy * dy + dx * dx
                if d < distance { distance = d; best = c }
            }
            #expect(abs(field.values[j * 1215 + i] - t.values[best]) < 1.5, "\(y) \(x): \(field.values[j * 1215 + i]) vs \(t.values[best])")
        }
        // corners of the target lie outside the rotated model domain
        #expect(field.values[0].isNaN && field.values[906_389].isNaN)
    }

    @Test func lookupRejectsWrongSizesAndNonDegrees() throws {
        #expect(throws: GribError.self) { try IconLookup(latitudes: [50], longitudes: [10, 11], target: d2TinyTarget) }
        #expect(throws: GribError.self) { try IconLookup(latitudes: [5000], longitudes: [10], target: d2TinyTarget) }
        let table = try IconLookup(latitudes: [50, 51], longitudes: [10, 10], target: d2TinyTarget)
        #expect(throws: GribError.self) { try table.resample(try GribDecoder.decode(GribBuilder().build(values()))) }
    }
}
