import Foundation
import Testing
@testable import RadarCore

private let run03 = TimeUtil.fromID("20261207T0300Z")!
private let layout = "https://opendata.dwd.de/weather/nwp/v1/m/icon-d2/p"

private func sample(_ name: String) throws -> [UInt8] {
    [UInt8](try Data(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/grib/icon-d2-20261207T0300Z-\(name).grib2")))
}

/// Serves the new DWD layout from the real sample files. Only hour 0 of T_2M is checked in: for the other hours the forecast time
/// (section 4, minutes) of that file is rewritten, everything else stays byte for byte as DWD published it.
private func newLayoutServer() throws -> Fetch {
    let t = try sample("T_2M-PT000H00M"), clat = try sample("CLAT"), clon = try sample("CLON")
    var s4 = 16
    while t[s4 + 4] != 4 { s4 += t[s4..<s4 + 4].reduce(0) { $0 << 8 | Int($1) } }
    let minutesAt = s4 + 18, section4 = s4
    return { url in
        let run = "r/2026-12-07T03%3A00/s/"
        if url == "\(layout)/T_2M/\(run)" {
            var html = ""
            for hour in 0...48 { html += "<a href=\"" + String(format: "PT%03dH00M.grib2", hour) + "\">f</a>\n" }
            return Array(html.utf8)
        }
        if url == "\(layout)/CLAT/\(run)PT000H00M.grib2" { return clat }
        if url == "\(layout)/CLON/\(run)PT000H00M.grib2" { return clon }
        let prefix = "\(layout)/T_2M/\(run)PT"
        guard url.hasPrefix(prefix), let hour = Int(url.dropFirst(prefix.count).prefix(3)) else { return Array("<html>404</html>".utf8) }
        var file = t
        precondition(file[section4 + 17] == 0)   // forecast time unit: minutes
        for i in 0..<4 { file[minutesAt + i] = UInt8(truncatingIfNeeded: (hour * 60) >> (8 * (3 - i))) }
        return file
    }
}

@Suite("ICON-D2 with real DWD files")
struct Icon2DRealDwdTests {
    @Test(arguments: RepoKind.allCases)
    func publishesARunFromTheNewDwdLayout(kind: RepoKind) async throws {
        let repo = try await kind.make()
        let cfg = smallConfig { c in
            c.layers = TempLayers.internalIDs; c.layerPauseSeconds = 0; c.temp.source = .icon_d2; c.temp.d2RunIntervalHours = 3
        }
        let spec = LayerCatalog.specs["temperature_d2"]!.resized(width: 128)
        let ingestor = LayerIngestor(spec: spec, config: cfg, repo: repo, fetch: try newLayoutServer(), owner: "a", sleep: { _ in },
                                     clock: { run03.addingTimeInterval(90 * 60) },
                                     // coarse target (0.1 degrees) for speed; the full 0.02 degree grid is checked in GribDecoderTests
                                     d2Target: RegularGrid(ni: 243, nj: 150, lat1: 43.18, lon1: -3.94, dLat: 0.1, dLon: 0.1))
        let r = try await ingestor.tick()
        #expect(r.published == "20261207T0300Z" && r.stored == 49 && r.failed == 0)
        let blob = try #require(try await repo.layerGetSlot(layer: "temperature_d2", runID: "20261207T0300Z", slotID: "20261207T1500Z"))
        let image = try ImagePipeline.decodeWebP(blob.data)
        let opaque = stride(from: 3, to: image.pixels.count, by: 4).filter { image.pixels[$0] == 255 }.count
        #expect(image.width == 128 && opaque > image.width * image.height / 2)   // the model domain covers Germany and its surroundings
    }
}
