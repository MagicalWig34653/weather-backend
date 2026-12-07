import Foundation
import Testing
@testable import RadarCore

private let now = TimeUtil.fromID("20261108T0800Z")!   // newest run = 06 UTC (published after 07:15)
private let run06 = TimeUtil.fromID("20261108T0600Z")!, run00 = TimeUtil.fromID("20261108T0000Z")!

/// Fake DWD open-data server in the layout of Dec 2026: listing HTML plus CCSDS GRIB files of a 20 cell grid (all cells
/// 280 K = 6.85 C, one hole) and its CLAT/CLON, no network.
final class FakeICON: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var urls: [String] = []
    var incompleteRuns: Set<String> = []
    var break_: @Sendable (String) -> Bool = { _ in false }   // file URL -> serve a broken file
    var template: UInt16 = 42
    var wrongTimeAt: Int?
    var fail: @Sendable (String) -> Bool = { _ in false }
    var value: Float = 280
    var serveAs: String?   // content variable instead of the requested one
    /// Each fake is its own model grid, so no test sees the lookup table another one built.
    let uuid = (0..<16).map { _ in UInt8.random(in: 0...255) }
    var count: Int { lock.withLock { urls.count } }
    /// Value files (without CLAT/CLON).
    var fileCount: Int { lock.withLock { urls.filter { $0.hasSuffix(".grib2") && !$0.contains("/CLAT/") && !$0.contains("/CLON/") }.count } }
    var coordinateCount: Int { lock.withLock { urls.filter { $0.contains("/CLAT/") || $0.contains("/CLON/") }.count } }

    var fetch: Fetch {
        { [self] url in
            lock.withLock { urls.append(url) }
            if fail(url) { throw URLError(.cannotConnectToHost) }
            // .../p/<PARAM>/r/<yyyy-MM-ddTHH%3A00>/s/[PT0hhH00M.grib2]
            let parts = url.split(separator: "/").map(String.init)
            let p = parts.firstIndex(of: "p")!
            let requested = parts[p + 1].lowercased(), stamp = parts[p + 3]
            let hh = String(stamp.dropFirst(11).prefix(2))
            if url.hasSuffix("/s/") {
                if incompleteRuns.contains(hh) { return Array("<a href=\"PT000H00M.grib2\">x</a>".utf8) }
                return Array(("<html><body>" + (0...48).map { "<a href=\"\(Icon2D.fileName(hour: $0))\">f</a>\n" }.joined()).utf8)
            }
            if break_(url) { return Array("<html>error</html>".utf8) }
            if requested == "clat" || requested == "clon" { return GribBuilder.coordinates(latitude: requested == "clat", uuid: uuid) }
            let hour = Int(parts.last!.dropFirst(2).prefix(3))!
            let variable = serveAs ?? requested
            var b = GribBuilder()
            b.gridUUID = uuid
            b.reference = (2026, 11, 8, Int(hh)!, 0, 0)
            b.forecast = UInt32((wrongTimeAt == hour ? hour + 1 : hour) * 60)
            b.packingTemplate = template
            switch variable { case "td_2m": b.number = 6; case "relhum_2m": b.category = 1; b.number = 1; default: break }
            var values = [Float?](repeating: variable == "relhum_2m" ? 42 : value, count: 20)
            values[0] = nil
            return b.build(values)
        }
    }
}

private func config(_ source: TempSource = .icon_d2, _ edit: (inout Config) -> Void = { _ in }) -> Config {
    smallConfig { c in
        c.layers = TempLayers.internalIDs; c.layerPauseSeconds = 0; c.temp.source = source; edit(&c)
    }
}

private func ingestor(_ id: String, _ repo: any Repo, _ cfg: Config, _ src: FakeICON, owner: String = "a") -> LayerIngestor {
    LayerIngestor(spec: LayerCatalog.specs[id]!.resized(width: 64), config: cfg, repo: repo, fetch: src.fetch, owner: owner, sleep: { _ in }, clock: { now }, d2Target: d2TinyTarget,
                  d2Lookups: IconLookupCache())
}

@Suite("ICON-D2 ingest")
struct Icon2DIngestorTests {
    @Test func urlsMatchTheRealDirectoryLayout() {
        #expect(Icon2D.url(run: run06, hour: 12, variable: "t_2m")
                == "https://opendata.dwd.de/weather/nwp/v1/m/icon-d2/p/T_2M/r/2026-11-08T06%3A00/s/PT012H00M.grib2")
        #expect(Icon2D.url(run: run00, hour: 48, variable: "relhum_2m").hasSuffix("/p/RELHUM_2M/r/2026-11-08T00%3A00/s/PT048H00M.grib2"))
        #expect(Icon2D.directoryURL(run: run06, variable: "td_2m") == "https://opendata.dwd.de/weather/nwp/v1/m/icon-d2/p/TD_2M/r/2026-11-08T06%3A00/s/")
    }

    @Test func listingMustOfferAll49Files() {
        var html = (0...47).map { "<a href=\"\(Icon2D.fileName(hour: $0))\">" }.joined()
        #expect(!Icon2D.listingIsComplete(Array(html.utf8)))
        #expect(!Icon2D.listingIsComplete(Array("<html><head><title>404 Not Found</title></head></html>".utf8)))
        html += "<a href=\"\(Icon2D.fileName(hour: 48))\">"
        #expect(Icon2D.listingIsComplete(Array(html.utf8)))
    }

    @Test func specsAreInternalAndShortEnough() {
        let expect: [(String, String, String)] = [("temperature_d2", "temperature", "t2m-d2-v1"), ("dewpoint_d2", "dewpoint", "td-d2-v1"), ("humidity_d2", "humidity", "rh-d2-v1")]
        for (id, pub, scale) in expect {
            let spec = LayerCatalog.specs[id]!
            #expect(id.count <= 16 && spec.publicID == pub && spec.scaleID == scale && spec.source == "icon_d2" && spec.tempVariant == .d2)
            #expect(spec.kind == .forecast && spec.stepSeconds == 3600 && spec.legend == nil && TempScale.load(id: scale) != nil)
        }
    }

    @Test(arguments: RepoKind.allCases)
    func publishesACompleteRunWithScaleAndColours(kind: RepoKind) async throws {
        let repo = try await kind.make()
        let cfg = config()
        let src = FakeICON()
        let r = try await ingestor("temperature_d2", repo, cfg, src).tick()
        #expect(r.isLeader && r.stored == 49 && r.published == "20261108T0600Z" && r.failed == 0)
        #expect(src.fileCount == 49 && src.coordinateCount == 2 && src.count == 52)   // one listing, 49 files, CLAT/CLON once, nothing else
        let body = try #require(try await LayerManifest.build(repo: repo, config: cfg, spec: LayerCatalog.specs["temperature_d2"]!.resized(width: 64)))
        let m = try #require(try JSONSerialization.jsonObject(with: Data(body)) as? [String: Any])
        #expect(m["layer"] as? String == "temperature" && m["source"] as? String == "icon_d2" && m["scale"] as? String == "t2m-d2-v1")
        #expect(m["kind"] as? String == "forecast" && m["step_minutes"] as? Int == 60 && m["forecast_horizon_minutes"] as? Int == 48 * 60)
        #expect(m["legend"] == nil && (m["modification_notice"] as? String)?.contains("ICON-D2") == true)
        let slots = try #require(m["slots"] as? [[String: String]])
        #expect(slots.count == 49 && slots.first?["kind"] == "analysis" && slots.last?["time"] == "2026-11-10T06:00:00Z")
        let ids = try #require(slots[12]["path"]).dropLast(5).split(separator: "/").map(String.init)
        let blob = try #require(try await repo.layerGetSlot(layer: "temperature_d2", runID: ids[0], slotID: ids[1]))
        let image = try ImagePipeline.decodeWebP(blob.data)
        #expect(image.width == 64 && image.height == RadarConstants.imageHeight(width: 64))
        let opaque = stride(from: 3, to: image.pixels.count, by: 4).filter { image.pixels[$0] == 255 }
        #expect(!opaque.isEmpty && opaque.count < image.pixels.count / 4)   // Germany box mostly outside the tiny grid, so mostly transparent
        let scale = TempScale.load(id: "t2m-d2-v1")!, c = scale.rgb(band: scale.bandIndex(6.85))
        let first = opaque[0] - 3
        #expect(Array(image.pixels[first..<first + 3]) == [c.0, c.1, c.2])
        // done: a second tick fetches nothing
        let calls = src.count
        let again = try await ingestor("temperature_d2", repo, cfg, src).tick()
        #expect(again.stored == 0 && src.count == calls)
    }

    @Test(arguments: RepoKind.allCases)
    func incompleteNewestRunFallsBackToThePreviousOneWithoutDownloads(kind: RepoKind) async throws {
        let repo = try await kind.make()
        let src = FakeICON(); src.incompleteRuns = ["06"]
        let r = try await ingestor("temperature_d2", repo, config(), src).tick()
        #expect(r.published == "20261108T0000Z" && r.stored == 49 && r.failed == 1 && r.failureClass == "unavailable")
        #expect(src.urls.filter { $0.contains("T06%3A00") }.count == 1)   // only the listing of the incomplete run
        let none = FakeICON(); none.incompleteRuns = ["06", "00"]
        let r2 = try await ingestor("dewpoint_d2", try await kind.make(), config { $0.temp.d2Params = ["td_2m"] }, none).tick()
        #expect(r2.stored == 0 && r2.published == nil && r2.failed == 2 && none.fileCount == 0)
    }

    @Test(arguments: RepoKind.allCases)
    func unknownTemplateDropsTheRunAsInvalid(kind: RepoKind) async throws {
        let repo = try await kind.make()
        let src = FakeICON(); src.template = 0
        let ing = ingestor("temperature_d2", repo, config(), src)
        await #expect(throws: ImageError.self) { try await ing.tick() }
        #expect(ing.failureClassOfLastError == "invalid")
        #expect(src.fileCount == 1)   // stops at the first file, no further downloads
        let latest = try await repo.layerLatestPublished(layer: "temperature_d2")
        #expect(latest == nil)
    }

    @Test(arguments: RepoKind.allCases)
    func wrongTimeBrokenFileOrWrongVariableAbortWithoutPublishing(kind: RepoKind) async throws {
        let repo = try await kind.make()
        let src = FakeICON(); src.wrongTimeAt = 5
        await #expect(throws: ImageError.self) { try await ingestor("temperature_d2", repo, config(), src).tick() }
        #expect(src.fileCount == 6)
        let latest = try await repo.layerLatestPublished(layer: "temperature_d2")
        #expect(latest == nil)
        let broken = FakeICON(); broken.break_ = { $0.contains("PT003H") }
        await #expect(throws: ImageError.self) { try await ingestor("temperature_d2", try await kind.make(), config(), broken).tick() }
        let swapped = FakeICON(); swapped.serveAs = "t_2m"   // dew point files that contain 2 m temperature: parameter check
        await #expect(throws: ImageError.self) { try await ingestor("dewpoint_d2", try await kind.make(), config(), swapped).tick() }
        #expect(swapped.fileCount == 1)
    }

    @Test(arguments: RepoKind.allCases)
    func transportErrorsAreRetriedThenGiveUpTheRun(kind: RepoKind) async throws {
        let repo = try await kind.make()
        let flaky = FakeICON(); let hits = Locked(0)
        flaky.fail = { url in url.contains("PT004H") && hits.withLock { $0 += 1; return $0 <= 2 } }
        let r = try await ingestor("temperature_d2", repo, config(), flaky).tick()
        #expect(r.published == "20261108T0600Z")   // two failures, third attempt works
        let dead = FakeICON(); dead.fail = { $0.contains("PT004H") }
        await #expect(throws: RunUnavailable.self) { try await ingestor("temperature_d2", try await kind.make(), config(), dead).tick() }
    }

    @Test(arguments: RepoKind.allCases)
    func switchAndParamsGateTheRequests(kind: RepoKind) async throws {
        for source in [TempSource.off, .wms] {
            let src = FakeICON()
            let r = try await ingestor("temperature_d2", try await kind.make(), config(source), src).tick()
            #expect(!r.isLeader && src.count == 0)
        }
        // dew point is the default parameter; humidity only when switched on; temperature always
        let src = FakeICON()
        let rh = try await ingestor("humidity_d2", try await kind.make(), config(), src).tick()
        #expect(!rh.isLeader && src.count == 0)
        let on = try await ingestor("humidity_d2", try await kind.make(), config { $0.temp.d2Params = ["relhum_2m"] }, src).tick()
        #expect(on.published != nil && src.urls.allSatisfy { $0.contains("/RELHUM_2M/") || $0.contains("/CLAT/") || $0.contains("/CLON/") })
        let temp = FakeICON()
        let t = try await ingestor("temperature_d2", try await kind.make(), config { $0.temp.d2Params = ["relhum_2m"] }, temp).tick()
        #expect(t.published != nil)
        let td = FakeICON()
        let d = try await ingestor("dewpoint_d2", try await kind.make(), config(), td).tick()
        #expect(d.published != nil && td.urls.allSatisfy { $0.contains("/TD_2M/") || $0.contains("/CLAT/") || $0.contains("/CLON/") })
    }

    @Test(arguments: RepoKind.allCases)
    func runIntervalSixOrThreeHoursAndSecondReplica(kind: RepoKind) async throws {
        let repo = try await kind.make()
        let src = FakeICON()
        let a = try await ingestor("temperature_d2", repo, config(), src).tick()
        let calls = src.count
        let b = try await ingestor("temperature_d2", repo, config(), src, owner: "b").tick()
        #expect(a.isLeader && !b.isLeader && src.count == calls)
        // 3 h interval: at 09:30 the newest run is 06 UTC (09:30 - 75 min = 08:15), at 10:30 it is 09 UTC
        let early = LayerIngestor(spec: LayerCatalog.specs["temperature_d2"]!.resized(width: 64), config: config { $0.temp.d2RunIntervalHours = 3 }, repo: try await kind.make(),
                                  fetch: src.fetch, owner: "a", sleep: { _ in }, clock: { TimeUtil.fromID("20261108T1030Z")! }, d2Target: d2TinyTarget)
        let r = try await early.tick()
        #expect(r.published == "20261108T0900Z")
    }
}

/// Measurement with the real files (not run without `ICON_D2_SAMPLE` = directory with `T_2M.grib2`, `CLAT.grib2`, `CLON.grib2`):
/// `ICON_D2_SAMPLE=<dir> swift test -c release -Xswiftc -enable-testing --filter realPipelineTiming`, numbers go to the test log.
@Suite("ICON-D2 real files")
struct Icon2DRealFileTests {
    @Test func realPipelineTiming() throws {
        guard let dir = ProcessInfo.processInfo.environment["ICON_D2_SAMPLE"] else { return }
        func read(_ name: String) throws -> [UInt8] { [UInt8](try Data(contentsOf: URL(fileURLWithPath: dir).appendingPathComponent(name))) }
        func clock() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 }
        var t = clock()
        func lap(_ step: String) { print("MEASURE \(step) \(Int((clock() - t) * 1000)) ms"); t = clock() }
        let lat = try GribDecoder.decode(try read("CLAT.grib2")).values, lon = try GribDecoder.decode(try read("CLON.grib2")).values
        lap("CLAT+CLON")
        let table = try IconLookup(latitudes: lat, longitudes: lon, target: .iconD2); lap("lookup")
        let message = try GribDecoder.decode(try read("T_2M.grib2")); lap("decode")
        let field = try table.resample(message); lap("resample")
        try MercatorRender.validate(field, kind: .temperatureC); lap("validate")
        let spec = LayerCatalog.specs["temperature_d2"]!
        let image = MercatorRender.image(field: field, kind: .temperatureC, scale: try #require(TempScale.load(id: "t2m-d2-v1")), bbox: spec.bbox, width: 1024)
        lap("render")
        let webp = try ImagePipeline.toWebP(image, lossless: true, method: 4); lap("webp")
        print("MEASURE valid \(field.validCount) webp \(webp.count) bytes")
        #expect(image.height == 1311)
    }
}
