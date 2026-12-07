import Foundation

/// Regular lat/lon grid, row-major from the southern row, west to east.
public struct RegularGrid: Sendable, Hashable {
    public var ni: Int, nj: Int
    public var lat1: Double, lon1: Double
    public var dLat: Double, dLon: Double
    public init(ni: Int, nj: Int, lat1: Double, lon1: Double, dLat: Double, dLon: Double) {
        self.ni = ni; self.nj = nj; self.lat1 = lat1; self.lon1 = lon1; self.dLat = dLat; self.dLon = dLon
    }
    /// The target of the ICON-D2 resampling: the extent and spacing of the `regular-lat-lon` product DWD offered until Dec 2026.
    public static let iconD2 = RegularGrid(ni: 1215, nj: 746, lat1: 43.18, lon1: -3.94, dLat: 0.02, dLon: 0.02)
}

/// A field on a regular grid (what `MercatorRender` draws); cells without a value are `Float.nan`.
public struct GribField: Sendable {
    public let grid: RegularGrid
    public let category: UInt8, number: UInt8
    public let values: [Float]
    public var validCount: Int { values.reduce(0) { $0 + ($1.isNaN ? 0 : 1) } }
}

/// For every point of the target grid the up to three nearest cell centres of the triangular grid with inverse-distance-squared
/// weights. Built once per grid UUID from CLAT/CLON (about 22 MB for ICON-D2), then every field is resampled with it.
public struct IconLookup: Sendable {
    /// Farther than this from the nearest cell centre = outside the model domain (centres are about 2 km apart).
    static let maxDistanceKm = 3.0
    private static let binDegrees = 0.05

    let target: RegularGrid
    let sourceCount: Int
    private let index: [Int32]   // 3 per target point, nearest first, -1 = none
    private let weight: [Float]  // 3 per target point

    /// - Parameters:
    ///   - latitudes: cell centres in degrees (CLAT), same order as the values of a field
    ///   - longitudes: cell centres in degrees (CLON)
    public init(latitudes: [Float], longitudes: [Float], target: RegularGrid) throws {
        let n = latitudes.count
        guard n > 0, longitudes.count == n else { throw GribError.invalid("CLAT/CLON size \(latitudes.count)/\(longitudes.count)") }
        guard latitudes.allSatisfy({ $0.isFinite && abs($0) <= 90 }), longitudes.allSatisfy({ $0.isFinite && abs($0) <= 360 }) else {
            throw GribError.invalid("CLAT/CLON are not degrees")
        }
        self.target = target; self.sourceCount = n

        // cells bucketed into bins over the target extent (plus a margin), as linked lists
        let margin = 4 * Self.binDegrees
        let south = target.lat1 - margin, west = target.lon1 - margin
        let rows = Int((Double(target.nj - 1) * target.dLat + 2 * margin) / Self.binDegrees) + 1
        let cols = Int((Double(target.ni - 1) * target.dLon + 2 * margin) / Self.binDegrees) + 1
        var head = [Int32](repeating: -1, count: rows * cols), next = [Int32](repeating: -1, count: n)
        for i in 0..<n {
            let r = Int(((Double(latitudes[i]) - south) / Self.binDegrees).rounded(.down))
            let c = Int(((Double(longitudes[i]) - west) / Self.binDegrees).rounded(.down))
            guard r >= 0, r < rows, c >= 0, c < cols else { continue }
            next[i] = head[r * cols + c]; head[r * cols + c] = Int32(i)
        }

        var index = [Int32](repeating: -1, count: target.ni * target.nj * 3)
        var weight = [Float](repeating: 0, count: target.ni * target.nj * 3)
        let kmPerDegree = 111.2, limit = Self.maxDistanceKm * Self.maxDistanceKm
        for j in 0..<target.nj {
            let lat = target.lat1 + Double(j) * target.dLat
            let kmPerLon = kmPerDegree * cos(lat * .pi / 180)
            let reachRow = Int(Self.maxDistanceKm / kmPerDegree / Self.binDegrees) + 1
            let reachCol = Int(Self.maxDistanceKm / max(kmPerLon, 1) / Self.binDegrees) + 1
            let row = Int((lat - south) / Self.binDegrees)
            for i in 0..<target.ni {
                let lon = target.lon1 + Double(i) * target.dLon
                let col = Int((lon - west) / Self.binDegrees)
                var best = (-1, -1, -1), dist = (Double.infinity, Double.infinity, Double.infinity)
                for r in max(row - reachRow, 0)...min(row + reachRow, rows - 1) {
                    for c in max(col - reachCol, 0)...min(col + reachCol, cols - 1) {
                        var k = Int(head[r * cols + c])
                        while k >= 0 {
                            let dy = (Double(latitudes[k]) - lat) * kmPerDegree, dx = (Double(longitudes[k]) - lon) * kmPerLon
                            let d = dx * dx + dy * dy
                            if d < dist.0 { best = (k, best.0, best.1); dist = (d, dist.0, dist.1) }
                            else if d < dist.1 { best = (best.0, k, best.1); dist = (dist.0, d, dist.1) }
                            else if d < dist.2 { best.2 = k; dist.2 = d }
                            k = Int(next[k])
                        }
                    }
                }
                guard dist.0 <= limit else { continue }
                let o = (j * target.ni + i) * 3
                func keep(_ slot: Int, _ k: Int, _ d: Double) {
                    guard k >= 0, d <= limit else { return }
                    index[o + slot] = Int32(k); weight[o + slot] = Float(1 / max(d, 1e-4))
                }
                keep(0, best.0, dist.0); keep(1, best.1, dist.1); keep(2, best.2, dist.2)
            }
        }
        self.index = index; self.weight = weight
    }

    /// The nearest cell decides whether there is a value (no dilution by holes); the valid neighbours are blended.
    public func resample(_ message: GribMessage) throws -> GribField {
        guard message.values.count == sourceCount else { throw GribError.invalid("\(message.values.count) values for \(sourceCount) grid cells") }
        var out = [Float](repeating: .nan, count: target.ni * target.nj)
        message.values.withUnsafeBufferPointer { v in
            index.withUnsafeBufferPointer { idx in
                for p in 0..<out.count {
                    let o = p * 3, first = Int(idx[o])
                    if first < 0 || v[first].isNaN { continue }
                    var sum = v[first] * weight[o], total = weight[o]
                    for s in 1...2 {
                        let k = Int(idx[o + s])
                        if k >= 0, !v[k].isNaN { sum += v[k] * weight[o + s]; total += weight[o + s] }
                    }
                    out[p] = sum / total
                }
            }
        }
        return GribField(grid: target, category: message.category, number: message.number, values: out)
    }
}

/// Lookup tables by grid UUID and target; the three ICON-D2 layers share one.
public final class IconLookupCache: @unchecked Sendable {
    public static let shared = IconLookupCache()
    public init() {}
    private let lock = NSLock()
    private var tables: [String: IconLookup] = [:]
    private func key(_ uuid: [UInt8], _ target: RegularGrid) -> String { "\(Hashing.sha256Hex(uuid))|\(target)" }

    func get(_ uuid: [UInt8], target: RegularGrid) -> IconLookup? { lock.withLock { tables[key(uuid, target)] } }

    func put(_ table: IconLookup, uuid: [UInt8]) {
        lock.withLock {
            if tables.count >= 2 { tables.removeAll() }  // a new model grid replaces the old one
            tables[key(uuid, table.target)] = table
        }
    }
}
