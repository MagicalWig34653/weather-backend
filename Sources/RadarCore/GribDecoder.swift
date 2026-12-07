import CAec
import Foundation

public enum GribError: Error, CustomStringConvertible, Equatable {
    /// Well-formed GRIB2 that this decoder deliberately does not handle (other template, other grid, ...).
    case unsupported(String)
    /// Truncated or inconsistent data.
    case invalid(String)
    public var description: String {
        switch self {
        case .unsupported(let reason): return "grib unsupported: \(reason)"
        case .invalid(let reason): return "grib invalid: \(reason)"
        }
    }
}

/// One decoded GRIB2 field on an unstructured grid: one value per cell in the order of the grid file, cells without a value
/// (bitmap) are `Float.nan`. Where the cells lie is not part of the file (see `IconLookup`, coordinates from CLAT/CLON).
public struct GribMessage: Sendable {
    /// UUID of the horizontal grid (section 3); values and coordinates only fit together with the same UUID.
    public let gridUUID: [UInt8]
    public let referenceTime: Date
    public let forecastMinutes: Int
    public let category: UInt8, number: UInt8
    public let values: [Float]
}

/// GRIB2 reader for exactly what DWD publishes for ICON-D2 single-level fields (checked 7 Dec 2026): section 3 template 101
/// (triangular, unstructured), section 4 template 0, section 5 template 42 (CCSDS, unpacked by libaec), section 6 bitmap or none,
/// section 7. Everything else throws `GribError.unsupported`; no eccodes needed. Only the first message of the data is read.
public enum GribDecoder {
    /// Upper bound of the number of cells (ICON-D2 has 542 040).
    static let maxPoints = 2_000_000

    public static func decode(_ data: [UInt8]) throws -> GribMessage {
        guard data.count >= 20, data[0..<4].elementsEqual("GRIB".utf8) else { throw GribError.invalid("no GRIB header") }
        guard data[7] == 2 else { throw GribError.unsupported("GRIB edition \(data[7])") }
        guard data[6] == 0 else { throw GribError.unsupported("discipline \(data[6])") }
        let total = Int(clamping: uint(data, 8, 8))
        guard total <= data.count, total >= 20 else { throw GribError.invalid("truncated message (\(data.count) of \(total) bytes)") }
        guard data[total - 4..<total].elementsEqual("7777".utf8) else { throw GribError.invalid("missing end marker") }

        var pos = 16
        var time: Date?
        var grid: (points: Int, uuid: [UInt8])?
        var product: (category: UInt8, number: UInt8, minutes: Int)?
        var packing: (count: Int, r: Float, e: Int, d: Int, bits: Int, flags: UInt8, blockSize: Int, rsi: Int)?
        var bitmap: ArraySlice<UInt8>?
        var hasBitmapSection = false, values7: ArraySlice<UInt8>?
        while pos < total - 4 {
            guard pos + 5 <= total - 4 else { throw GribError.invalid("truncated section header") }
            let length = Int(uint(data, pos, 4)), number = data[pos + 4]
            guard length >= 5, pos + length <= total - 4 else { throw GribError.invalid("section \(number) length \(length) out of range") }
            func at(_ octet: Int) -> Int { pos + octet - 1 }  // octet n of the section
            switch number {
            case 1:
                guard length >= 19 else { throw GribError.invalid("section 1 too short") }
                var c = DateComponents(); c.calendar = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "UTC")
                c.year = Int(uint(data, at(13), 2)); c.month = Int(data[at(15)]); c.day = Int(data[at(16)])
                c.hour = Int(data[at(17)]); c.minute = Int(data[at(18)]); c.second = Int(data[at(19)])
                guard let date = c.date else { throw GribError.invalid("reference time") }
                time = date
            case 3:
                guard length >= 14 else { throw GribError.invalid("section 3 too short") }
                guard data[at(6)] == 0 else { throw GribError.unsupported("grid definition source \(data[at(6)])") }
                let template = Int(uint(data, at(13), 2))
                guard template == 101 else { throw GribError.unsupported("grid template 3.\(template)") }
                guard length >= 35 else { throw GribError.invalid("section 3 too short") }
                grid = (Int(uint(data, at(7), 4)), Array(data[at(20)..<at(36)]))
            case 4:
                guard length >= 22 else { throw GribError.invalid("section 4 too short") }
                let template = Int(uint(data, at(8), 2))
                guard template == 0 else { throw GribError.unsupported("product template 4.\(template)") }
                let unit = data[at(18)], amount = Int(uint(data, at(19), 4))
                switch unit {
                case 0: product = (data[at(10)], data[at(11)], amount)
                case 1: product = (data[at(10)], data[at(11)], amount * 60)
                default: throw GribError.unsupported("forecast time unit \(unit)")
                }
            case 5:
                guard length >= 11 else { throw GribError.invalid("section 5 too short") }
                let template = Int(uint(data, at(10), 2))
                guard template == 42 else { throw GribError.unsupported("packing template 5.\(template)") }
                guard length >= 25 else { throw GribError.invalid("section 5 too short") }
                let r = Float(bitPattern: UInt32(uint(data, at(12), 4)))
                func signMagnitude(_ octet: Int) -> Int {
                    let v = Int(uint(data, at(octet), 2)); return v & 0x8000 != 0 ? -(v & 0x7FFF) : v
                }
                packing = (Int(uint(data, at(6), 4)), r, signMagnitude(16), signMagnitude(18), Int(data[at(20)]),
                           data[at(22)], Int(data[at(23)]), Int(uint(data, at(24), 2)))
                guard (0...32).contains(packing!.bits) else { throw GribError.unsupported("bits per value \(packing!.bits)") }
            case 6:
                guard length >= 6 else { throw GribError.invalid("section 6 too short") }
                hasBitmapSection = true
                switch data[at(6)] {
                case 0: bitmap = data[at(7)..<pos + length]
                case 255: bitmap = nil
                default: throw GribError.unsupported("bitmap indicator \(data[at(6)])")
                }
            case 7:
                values7 = data[at(6)..<pos + length]
            case 2: break  // local use, ignored
            case 8: break
            default: throw GribError.unsupported("section \(number)")
            }
            pos += length
        }
        guard let time, let grid, let product, let packing, hasBitmapSection, let values7 else { throw GribError.invalid("missing section") }
        let cells = grid.points
        guard cells > 0, cells <= maxPoints else { throw GribError.invalid("grid size \(cells)") }
        if let bitmap {
            guard bitmap.count * 8 >= cells else { throw GribError.invalid("bitmap too short") }
            let set = bitmap.withUnsafeBufferPointer { bm in (0..<cells).reduce(0) { $0 + (bm[$1 >> 3] & (0x80 >> UInt8($1 & 7)) != 0 ? 1 : 0) } }
            guard set == packing.count else { throw GribError.invalid("bitmap marks \(set) points, section 5 says \(packing.count)") }
        } else {
            guard packing.count == cells else { throw GribError.invalid("value count \(packing.count) for \(cells) cells") }
        }

        let count = packing.count
        // 0 bits: constant field, section 7 is empty
        let width = packing.bits == 0 ? 0 : packing.bits > 24 ? 4 : packing.bits > 16 ? (packing.flags & UInt8(AEC_DATA_3BYTE) != 0 ? 3 : 4) : packing.bits > 8 ? 2 : 1
        let samples = width == 0 || count == 0 ? [] : try unpack(values7, bytes: count * width, bits: packing.bits,
                                                                flags: packing.flags, blockSize: packing.blockSize, rsi: packing.rsi)
        let scale = Float(pow(2.0, Double(packing.e))), divisor = Float(pow(10.0, Double(packing.d)))
        var out = [Float](repeating: .nan, count: cells)
        var used = 0
        samples.withUnsafeBufferPointer { src in
            func next() -> Float {
                var x: UInt32 = 0
                for i in 0..<width { x = x << 8 | UInt32(src[used * width + i]) }  // AEC_DATA_MSB
                used += 1
                return (packing.r + Float(x) * scale) / divisor
            }
            if let bitmap {
                bitmap.withUnsafeBufferPointer { bm in
                    for i in 0..<cells where bm[i >> 3] & (0x80 >> UInt8(i & 7)) != 0 { out[i] = next() }
                }
            } else {
                for i in 0..<cells { out[i] = next() }
            }
        }
        return GribMessage(gridUUID: grid.uuid, referenceTime: time, forecastMinutes: product.minutes,
                           category: product.category, number: product.number, values: out)
    }

    /// CCSDS 121.0 (template 5.42) through libaec; output is big-endian and must be exactly `bytes` long.
    private static func unpack(_ packed: ArraySlice<UInt8>, bytes: Int, bits: Int, flags: UInt8, blockSize: Int, rsi: Int) throws -> [UInt8] {
        guard !packed.isEmpty else { throw GribError.invalid("data section is empty") }
        guard [8, 16, 32, 64].contains(blockSize), (1...4096).contains(rsi) else { throw GribError.unsupported("CCSDS block size \(blockSize), rsi \(rsi)") }
        var out = [UInt8](repeating: 0, count: bytes)
        var produced = 0
        let status: Int32 = out.withUnsafeMutableBufferPointer { dst in
            packed.withUnsafeBufferPointer { src in
                var stream = aec_stream()
                stream.next_in = src.baseAddress
                stream.avail_in = src.count
                stream.next_out = dst.baseAddress
                stream.avail_out = bytes
                stream.bits_per_sample = UInt32(bits)
                stream.block_size = UInt32(blockSize)
                stream.rsi = UInt32(rsi)
                stream.flags = UInt32(flags) | UInt32(AEC_DATA_MSB)
                let status = aec_buffer_decode(&stream)
                produced = stream.total_out
                return status
            }
        }
        guard status == AEC_OK else { throw GribError.invalid("CCSDS data (libaec \(status))") }
        guard produced == bytes else { throw GribError.invalid("data section too short (\(produced) of \(bytes) bytes)") }
        return out
    }

    private static func uint(_ data: [UInt8], _ index: Int, _ bytes: Int) -> UInt64 {
        var v: UInt64 = 0
        for i in 0..<bytes { v = v << 8 | UInt64(data[index + i]) }
        return v
    }
}
