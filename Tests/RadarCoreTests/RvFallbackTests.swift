import Foundation
import Testing
@testable import RadarCore

/// Grid header of the real RV composite (opendata.dwd.de, 11 Dec 2026).
private let rvProjdef = "+proj=stere +lat_ts=60 +lat_0=90 +lon_0=10 +x_0=543196.83521776402 +y_0=3622588.8619310022 +units=m "
    + "+a=6378137 +b=6356752.3142451802 +no_defs"

/// One RV file on a coarse 20 km grid (55 x 60 = the 1100 x 1200 km of the real one), the same raw value everywhere.
private func rvFile(raw: Double) -> [UInt8] {
    var f = OdimFixture(width: 55, height: 60, fill: { _, _ in raw })
    f.projdef = rvProjdef; f.xscale = 20_000; f.yscale = 20_000; f.quantity = "ACRR"
    f.gain = 0.001; f.offset = -0.001; f.nodata = 4_294_967_295; f.undetect = 0
    return f.make()
}

/// Minimal ustar archive like the DWD one (`composite_rv_YYYYMMDD_HHMM_MMM-hd5`, minutes 000 to 120).
private func rvTar(stamp: String, file: [UInt8], minutes: [Int] = Array(stride(from: 0, through: 120, by: 5))) -> [UInt8] {
    var out: [UInt8] = []
    for minute in minutes {
        var header = [UInt8](repeating: 0, count: 512)
        func put(_ text: String, _ at: Int) { for (i, b) in text.utf8.enumerated() { header[at + i] = b } }
        put("composite_rv_\(stamp)_\(String(format: "%03d", minute))-hd5", 0)
        put(String(format: "%011o", file.count), 124)
        put("0", 156); put("ustar", 257)
        out += header + file + [UInt8](repeating: 0, count: (512 - file.count % 512) % 512)
    }
    return out + [UInt8](repeating: 0, count: 1024)
}

/// raw 51 -> 0.05 mm in 5 minutes -> class [0.4 - 1.0) mm/h of the DWD legend, #019934.
private let wetRaw = 51.0
private let wetColor: [UInt8] = [0x01, 0x99, 0x34, 255]
private let run0Tar = rvTar(stamp: "20261030_1105", file: rvFile(raw: wetRaw))

private final class Calls: @unchecked Sendable {
    let urls = Locked<[String]>([])
    let now = Locked<Date>(run0.addingTimeInterval(200))
    var wms: Int { urls.withLock { $0.filter { !$0.hasSuffix(".tar") }.count } }
}

private func pixel(_ image: RGBAImage, _ x: Int, _ y: Int) -> [UInt8] {
    let o = (y * image.width + x) * 4
    return Array(image.pixels[o..<o + 4])
}

@Suite("Radar DE fallback: DWD RV raw data")
struct RvFallbackTests {
    @Test func wmsFailsRunIsPublishedFromRawData() async throws {
        let cfg = smallConfig()
        let repo = MemoryRepo()
        let calls = Calls()
        let ingestor = Ingestor(config: cfg, repo: repo, fetch: { url in
            calls.urls.withLock { $0.append(url) }
            return url.hasSuffix(".tar") ? run0Tar : xmlError
        }, owner: "a", sleep: { _ in })
        #expect(try await ingestor.process(run: run0))
        #expect(try await repo.isPublished(runID: TimeUtil.toID(run0)))
        #expect(calls.urls.withLock { $0.last } == "https://opendata.dwd.de/weather/radar/composite/rv/composite_rv_20261030_1105.tar")
        let slots = TimeUtil.slots(of: run0)
        #expect(slots.count == 25)
        for slot in slots {
            let stored = try #require(try await repo.getSlot(runID: TimeUtil.toID(run0), slotID: TimeUtil.toID(slot)))
            #expect(stored.contentType == "image/webp")
            let image = try ImagePipeline.decodeWebP(stored.data)
            #expect(image.width == cfg.width && image.height == cfg.height)
            // Same extent as the WMS image: the whole bbox lies inside the RV grid, so every corner has a value.
            for (x, y) in [(0, 0), (cfg.width - 1, 0), (0, cfg.height - 1), (cfg.width - 1, cfg.height - 1), (cfg.width / 2, cfg.height / 2)] {
                #expect(pixel(image, x, y) == wetColor)
            }
        }
        let manifest = try #require(try await Manifest.build(repo: repo, config: cfg))
        let json = try #require(try JSONSerialization.jsonObject(with: Data(manifest)) as? [String: Any])
        #expect((json["slots"] as? [Any])?.count == 25)
    }

    @Test func slowWmsSwitchesToRawDataAtTheDeadline() async throws {
        let cfg = smallConfig()
        let repo = MemoryRepo()
        let calls = Calls()
        // every WMS request takes 30 s (the request timeout) and fails
        let ingestor = Ingestor(config: cfg, repo: repo, fetch: { url in
            calls.urls.withLock { $0.append(url) }
            if url.hasSuffix(".tar") { return run0Tar }
            calls.now.withLock { $0 = $0.addingTimeInterval(30) }
            throw FakeDwd.NetworkError()
        }, owner: "a", sleep: { seconds in calls.now.withLock { $0 = $0.addingTimeInterval(seconds) } },
        clock: { calls.now.withLock { $0 } })
        #expect(try await ingestor.process(run: run0))
        #expect(calls.wms <= 4)
        // published well below 20 minutes after the nominal time
        #expect(calls.now.withLock { $0 }.timeIntervalSince(run0) <= 200 + 120 + 30)
    }

    @Test func healthyWmsNeverTouchesRawData() async throws {
        let cfg = smallConfig()
        let calls = Calls()
        let dwd = FakeDwd(cfg)
        let ingestor = Ingestor(config: cfg, repo: MemoryRepo(), fetch: { url in
            calls.urls.withLock { $0.append(url) }
            return try await dwd.fetch(url)
        }, owner: "a", sleep: { _ in }, transcode: memoizedTranscode)
        #expect(try await ingestor.process(run: run0))
        #expect(calls.urls.withLock { $0.allSatisfy { !$0.hasSuffix(".tar") } })
    }

    @Test(arguments: [
        Array("<html>404 Not Found</html>".utf8),
        rvTar(stamp: "20261030_1105", file: rvFile(raw: wetRaw), minutes: [0, 5, 10]),  // incomplete
        rvTar(stamp: "20261030_1100", file: rvFile(raw: wetRaw)),                      // wrong run
        rvTar(stamp: "20261030_1105", file: rvFile(raw: 4_294_967_295)),               // no measured cell
    ])
    func brokenRawDataPublishesNothing(tar: [UInt8]) async throws {
        let repo = MemoryRepo()
        let ingestor = Ingestor(config: smallConfig(), repo: repo, fetch: { url in url.hasSuffix(".tar") ? tar : xmlError },
                                owner: "a", sleep: { _ in })
        await #expect(throws: RunUnavailable.self) { try await ingestor.process(run: run0) }
        #expect(try await !repo.isPublished(runID: TimeUtil.toID(run0)))
    }
}

@Suite("RV rendering")
struct RvRenderTests {
    /// The corner coordinates the DWD file states for its own grid must land on the grid corners (to within a few metres).
    @Test(arguments: [
        (55.862087108249824, 1.463301510256666, 0.0, 0.0), (55.845438563255755, 18.73161645466747, 1_100_000.0, 0.0),
        (45.696425377390064, 3.5669946350078914, 0.0, -1_200_000.0), (45.68460578137082, 16.580869348598274, 1_100_000.0, -1_200_000.0),
    ])
    func polarStereographicHitsTheStatedCorners(lat: Double, lon: Double, x: Double, y: Double) throws {
        let p = try PolarStereo.parse(rvProjdef, cell: 1000).forward(lat: lat, lon: lon)
        #expect(abs(p.x - x) < 5 && abs(p.y - y) < 5, "\(p)")
    }

    /// Class bounds of the DWD style (mm per 5 minutes); the push evaluation reads exactly these colours back.
    @Test func coloursFollowTheDwdStyle() {
        func rgba(_ v: Float) -> [UInt8] { let c = RvRender.color(v); return [c.0, c.1, c.2, c.3] }
        #expect(rgba(.nan) == [126, 126, 126, 77])
        #expect(rgba(-.infinity) == [255, 255, 255, 0])
        #expect(rgba(0.007) == [255, 255, 255, 0])
        #expect(rgba(0.008) == [0x33, 0xFF, 0xFF, 255])
        #expect(rgba(0.017) == [0x1A, 0xCC, 0x9A, 255])
        #expect(rgba(30) == [0x00, 0x00, 0xFE, 255])
        // every class maps back to its own push intensity class (1 to 15)
        for (i, c) in RvRender.classes.enumerated() {
            #expect(PushIntensity.classify(r: c.rgb.0, g: c.rgb.1, b: c.rgb.2, a: 255) == i + 1)
        }
    }
}
