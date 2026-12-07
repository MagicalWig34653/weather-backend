import CAec
import Foundation
@testable import RadarCore

/// A coarse target grid of 5 x 4 points at 1 degree, south-west corner 10 E / 50 N; the synthetic cells sit exactly on its points.
let d2TinyTarget = RegularGrid(ni: 5, nj: 4, lat1: 50, lon1: 10, dLat: 1, dLon: 1)
let d2TinyLatitudes: [Float?] = (0..<20).map { Float(50 + $0 / 5) }
let d2TinyLongitudes: [Float?] = (0..<20).map { Float(10 + $0 % 5) }

/// Writes small GRIB2 messages with the layout DWD uses for ICON-D2 (sections 1-3-4-5-6-7: triangular grid 3.101, CCSDS 5.42,
/// bitmap), to test the decoder with chosen values. Values are `nil` where the bitmap has a hole.
struct GribBuilder {
    var gridTemplate: UInt16 = 101
    var gridUUID = [UInt8](repeating: 7, count: 16)
    var packingTemplate: UInt16 = 42
    var bits = 16
    var e = -7, d = 0
    var category: UInt8 = 0, number: UInt8 = 0
    var reference = (2026, 11, 8, 6, 0, 0)
    var unit: UInt8 = 0
    var forecast: UInt32 = 720
    var useBitmap = true
    var truncate = 0

    private func be(_ v: UInt64, _ n: Int) -> [UInt8] { (0..<n).map { UInt8(truncatingIfNeeded: v >> UInt64(8 * (n - 1 - $0))) } }
    private func section(_ number: UInt8, _ body: [UInt8]) -> [UInt8] { be(UInt64(body.count + 5), 4) + [number] + body }
    private func sm16(_ v: Int) -> [UInt8] { be(UInt64(v < 0 ? 0x8000 | -v : v), 2) }

    private func ccsds(_ xs: [UInt32], flags: UInt32) -> [UInt8] {
        if xs.isEmpty { return [] }
        let width = bits > 16 ? 3 : bits > 8 ? 2 : 1
        let raw = xs.flatMap { be(UInt64($0), width) }
        var out = [UInt8](repeating: 0, count: raw.count * 2 + 1024)
        let capacity = out.count
        var length = 0
        out.withUnsafeMutableBufferPointer { dst in
            raw.withUnsafeBufferPointer { src in
                var stream = aec_stream()
                stream.next_in = src.baseAddress; stream.avail_in = src.count
                stream.next_out = dst.baseAddress; stream.avail_out = capacity
                stream.bits_per_sample = UInt32(bits); stream.block_size = 32; stream.rsi = 128; stream.flags = flags
                precondition(aec_buffer_encode(&stream) == AEC_OK)
                length = stream.total_out
            }
        }
        return Array(out.prefix(length))
    }

    func build(_ values: [Float?]) -> [UInt8] {
        let present = values.compactMap { $0 }
        let r = present.min() ?? 0
        let scale = Float(pow(2.0, Double(e))), div = Float(pow(10.0, Double(d)))
        let xs = present.map { UInt32(((($0 * div) - r) / scale).rounded()) }
        var bitmap = [UInt8](repeating: 0, count: (values.count + 7) / 8)
        for (i, v) in values.enumerated() where v != nil { bitmap[i >> 3] |= 0x80 >> UInt8(i & 7) }
        let (y, mo, da, h, mi, s) = reference
        let s1 = section(1, be(78, 2) + be(0, 2) + [19, 1, 1] + be(UInt64(y), 2) + [UInt8(mo), UInt8(da), UInt8(h), UInt8(mi), UInt8(s), 0, 1])
        let s2 = section(2, [UInt8](repeating: 0, count: 22))
        var g3: [UInt8] = [0]
        g3 += be(UInt64(values.count), 4)
        g3 += [0, 0]
        g3 += be(UInt64(gridTemplate), 2)
        g3 += [6, 0, 0, 47, 1]
        g3 += gridUUID
        let s3 = section(3, g3)
        var g4: [UInt8] = be(0, 2)
        g4 += be(0, 2)
        g4 += [category, number, 2, 0, 0]
        g4 += be(0, 2)
        g4 += [0, unit]
        g4 += be(UInt64(forecast), 4)
        g4 += [103, 0]
        g4 += be(2, 4)
        g4 += [255, 0]
        g4 += be(0, 4)
        let s4 = section(4, g4)
        let flags: UInt8 = 0x0e   // 3 byte, MSB, preprocessing, as in the DWD files
        var g5: [UInt8] = be(UInt64(xs.count), 4)
        g5 += be(UInt64(packingTemplate), 2)
        g5 += be(UInt64(r.bitPattern), 4)
        g5 += sm16(e)
        g5 += sm16(d)
        g5 += [UInt8(bits), 0, flags, 32, 0, 128]
        let s5 = section(5, g5)
        let s6 = section(6, useBitmap ? [0] + bitmap : [255])
        let s7 = section(7, ccsds(xs, flags: UInt32(flags)))
        var body: [UInt8] = s1
        for part in [s2, s3, s4, s5, s6, s7, Array("7777".utf8)] { body += part }
        let total = 16 + body.count
        var message: [UInt8] = Array("GRIB".utf8)
        message += [0xFF, 0xFF, 0, 2]
        message += be(UInt64(total), 8)
        message += body
        if truncate > 0 { message.removeLast(truncate) }
        return message
    }

    /// CLAT or CLON of the synthetic grid (category 191, number 1 or 2), without bitmap like the DWD files.
    static func coordinates(latitude: Bool, uuid: [UInt8] = [UInt8](repeating: 7, count: 16)) -> [UInt8] {
        var b = GribBuilder()
        b.gridUUID = uuid; b.category = 191; b.number = latitude ? 1 : 2; b.useBitmap = false; b.forecast = 0
        return b.build(latitude ? d2TinyLatitudes : d2TinyLongitudes)
    }
}
