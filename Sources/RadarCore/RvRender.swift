import Foundation

/// Second source of the German radar when the WMS fails: the DWD RV composite on opendata, one tar per run with 25 ODIM HDF5 files
/// (`_000` to `_120` minutes, 1 km, polar stereographic, precipitation in mm per 5 minutes). Rendered into the same image as the WMS
/// (EPSG:3857, `RadarConstants.bbox`, colours of the DWD style of `dwd:Niederschlagsradar`), so clients see no difference. The magenta
/// coverage outline the WMS draws on top is not reproduced.
public enum RvRender {
    public static let defaultBaseURL = "https://opendata.dwd.de/weather/radar/composite/rv"
    /// 5.7 MB on a day with moderate rain (11 Dec 2026); 25 uncompressed grids would be 132 MB.
    public static let maxTarBytes = 40_000_000

    private static func stamp(_ run: Date) -> String {
        let id = TimeUtil.toID(run)  // 20261211T1640Z
        return "\(id.prefix(8))_\(id.dropFirst(9).prefix(4))"
    }

    public static func url(base: String, run: Date) -> String { "\(base)/composite_rv_\(stamp(run)).tar" }

    /// The files of `run` by slot index; throws unless all of them are there (a 404 page or a half file is no run).
    static func files(tar: [UInt8], run: Date) throws -> [[UInt8]] {
        var found: [String: Range<Int>] = [:]
        var at = 0
        while at + 512 <= tar.count, tar[at] != 0 {
            let name = String(decoding: tar[at..<at + 100].prefix { $0 != 0 }, as: UTF8.self)
            let octal = String(decoding: tar[(at + 124)..<(at + 136)].filter { $0 >= 0x30 && $0 <= 0x37 }, as: UTF8.self)
            guard let size = Int(octal, radix: 8), size <= tar.count - at - 512 else { throw ImageError.invalid("rv: broken archive") }
            found[name] = (at + 512)..<(at + 512 + size)
            at += 512 + (size + 511) / 512 * 512
        }
        return try (0..<TimeUtil.forecastSlots).map { index in
            let name = "composite_rv_\(stamp(run))_\(String(format: "%03d", index * Int(TimeUtil.step) / 60))-hd5"
            guard let range = found[name] else { throw ImageError.invalid("rv: \(name) missing") }
            return Array(tar[range])
        }
    }

    /// Colours of the DWD style (WMS GetStyles, `ColorMap type="intervals"`, read 11 Dec 2026): a class holds values below `below`
    /// (mm per 5 minutes) and from the previous bound on. Below 0.008 (0.1 mm/h) is transparent.
    static let classes: [(below: Float, rgb: (UInt8, UInt8, UInt8))] = [
        (0.017, (0x33, 0xFF, 0xFF)), (0.033, (0x1A, 0xCC, 0x9A)), (0.083, (0x01, 0x99, 0x34)), (0.167, (0x4D, 0xB3, 0x1B)),
        (0.25, (0x99, 0xCC, 0x01)), (0.417, (0xCC, 0xE6, 0x01)), (0.625, (0xFF, 0xFF, 0x01)), (0.833, (0xFF, 0xC4, 0x01)),
        (1.25, (0xFF, 0x89, 0x01)), (2.5, (0xFF, 0x45, 0x01)), (3.75, (0xFE, 0x00, 0x00)), (6.25, (0xE5, 0x00, 0x4C)),
        (8.333, (0xCC, 0x00, 0x98)), (12.5, (0x66, 0x00, 0xCB)), (.infinity, (0x00, 0x00, 0xFE)),
    ]

    /// RGBA as the WMS delivers it: `NaN` (no data) is the grey mask, no echo is transparent white.
    static func color(_ value: Float) -> (UInt8, UInt8, UInt8, UInt8) {
        if value.isNaN { return (126, 126, 126, 77) }
        guard value >= 0.008, let c = classes.first(where: { value < $0.below }) else { return (255, 255, 255, 0) }
        return (c.rgb.0, c.rgb.1, c.rgb.2, 255)
    }

    /// One RV file to the coloured Germany image. `table` caches the grid mapping across the files of a run.
    static func image(file: [UInt8], width: Int, table: inout OperaLookup?) throws -> RGBAImage {
        let composite = try OdimHDF5.read(file)
        guard composite.quantity == "ACRR" else { throw ImageError.invalid("rv quantity \(composite.quantity)") }
        // a file without any measured cell is a broken product, not a dry day
        guard composite.values.contains(where: { !$0.isNaN }) else { throw ImageError.invalid("rv: no measured cell") }
        if table?.sourceWidth != composite.width || table?.sourceHeight != composite.height {
            let projection = try PolarStereo.parse(composite.projdef, cell: composite.xscale)
            table = OperaLookup(forward: projection.forward, sourceWidth: composite.width, sourceHeight: composite.height,
                                xscale: composite.xscale, yscale: composite.yscale, bbox: RadarConstants.bbox, width: width)
        }
        let mapping = table!
        let values = mapping.resample(composite.values)
        var pixels = [UInt8](repeating: 0, count: values.count * 4)
        for i in 0..<values.count {
            let c = color(values[i])
            pixels[i * 4] = c.0; pixels[i * 4 + 1] = c.1; pixels[i * 4 + 2] = c.2; pixels[i * 4 + 3] = c.3
        }
        return RGBAImage(width: mapping.width, height: mapping.height, pixels: pixels)
    }
}

/// North polar stereographic projection on the ellipsoid (Snyder 1987, eq. 15-9, 14-15, 21-33/34) of the RV grid.
struct PolarStereo: Sendable {
    let lon0: Double, falseEasting: Double, falseNorthing: Double
    private let e: Double, scale: Double

    /// `+proj=stere +lat_ts=… +lat_0=90 +lon_0=… +x_0=… +y_0=… +a=… +b=…`; other definitions throw.
    /// `x_0`/`y_0` point at the centre of the top left cell: the grid edge lies half a cell (`cell` metres) further out
    /// (checked against the corner coordinates the file states).
    static func parse(_ projdef: String, cell: Double) throws -> PolarStereo {
        var values: [String: Double] = [:]
        var proj = ""
        for token in projdef.split(separator: " ") {
            let kv = token.drop(while: { $0 == "+" }).split(separator: "=", maxSplits: 1).map(String.init)
            guard kv.count == 2 else { continue }
            if kv[0] == "proj" { proj = kv[1] } else if let v = Double(kv[1]) { values[kv[0]] = v }
        }
        guard proj == "stere", values["lat_0"] == 90, let latTS = values["lat_ts"], let lon0 = values["lon_0"],
              let a = values["a"], let b = values["b"], a > 0, b > 0, b <= a else {
            throw ImageError.invalid("unexpected projection '\(projdef)'")
        }
        return PolarStereo(latTS: latTS, lon0: lon0, a: a, b: b,
                           falseEasting: (values["x_0"] ?? 0) + cell / 2, falseNorthing: (values["y_0"] ?? 0) - cell / 2)
    }

    private init(latTS: Double, lon0: Double, a: Double, b: Double, falseEasting: Double, falseNorthing: Double) {
        self.lon0 = lon0; self.falseEasting = falseEasting; self.falseNorthing = falseNorthing
        let e = (1 - (b * b) / (a * a)).squareRoot()
        self.e = e
        let phi = latTS * .pi / 180
        let m = cos(phi) / (1 - e * e * sin(phi) * sin(phi)).squareRoot()
        scale = a * m / PolarStereo.t(phi, e: e)
    }

    private static func t(_ phi: Double, e: Double) -> Double {
        let s = e * sin(phi)
        return tan(.pi / 4 - phi / 2) / pow((1 - s) / (1 + s), e / 2)
    }

    /// Projected metres (x east, y north) from the top left grid edge.
    func forward(lat: Double, lon: Double) -> (x: Double, y: Double) {
        let rho = scale * PolarStereo.t(lat * .pi / 180, e: e)
        let dl = (lon - lon0) * .pi / 180
        return (falseEasting + rho * sin(dl), falseNorthing - rho * cos(dl))
    }
}
