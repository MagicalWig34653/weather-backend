import Foundation
import Testing
@testable import RadarCore

// `GET /healthz/sources` (alert for stale sources, 6 Dec 2026): 200 only if every enabled layer has data that is not older than
// max(6 h, 2 x publish cadence). Ids and minutes only, no data. Real Api against the repo fakes, injected clock.

@Suite("Source health (stale sources alert)")
struct SourceHealthTests {
    private func publish(_ repo: any Repo, layer: String, nominal: Date) async throws {
        let id = TimeUtil.toID(nominal)
        #expect(try await repo.layerTryClaim(layer: layer, runID: id, nominal: nominal, owner: "seed", leaseSeconds: 600, maxAttempts: 4))
        try await repo.layerPutSlot(layer: layer, SlotRef(runID: id, slotID: id, slotIndex: 0, slotTime: nominal), contentType: "image/webp", data: [1, 2, 3])
        #expect(try await repo.layerPublish(layer: layer, runID: id, owner: "seed", expectedSlots: 1))
    }

    private func setup(layers: [String], temp: TempSource = .off, _ edit: (inout Config) -> Void = { _ in }) async throws -> (any Repo, Config) {
        let repo = try await RepoKind.memory.make()
        let cfg = smallConfig { c in c.layers = layers; c.temp.source = temp; edit(&c) }
        let ing = Ingestor(config: cfg, repo: repo, fetch: FakeDwd(cfg).fetch, owner: "a", sleep: { _ in }, transcode: memoizedTranscode)
        #expect(try await ing.process(run: run0))
        return (repo, cfg)
    }

    private func call(_ repo: any Repo, _ cfg: Config, hoursLater: Double) async throws -> (Int, String) {
        let at = Date().addingTimeInterval(hoursLater * 3600)
        let r = try await Api(repo: repo, config: cfg, clock: { at }).handle(path: "/healthz/sources", ifNoneMatch: nil)
        return (r.status, String(decoding: r.body, as: UTF8.self))
    }

    @Test func freshSourcesAnswer200() async throws {
        let (repo, cfg) = try await setup(layers: ["pressure", "lightning"])
        try await publish(repo, layer: "pressure", nominal: run0)
        try await publish(repo, layer: "lightning", nominal: run0)
        let (status, body) = try await call(repo, cfg, hoursLater: 1)
        #expect(status == 200 && body == "ok\n")
    }

    @Test func sixHoursWithoutNewImageAlarms() async throws {
        let (repo, cfg) = try await setup(layers: ["pressure", "lightning"])
        try await publish(repo, layer: "pressure", nominal: run0)
        try await publish(repo, layer: "lightning", nominal: run0)
        let (status, body) = try await call(repo, cfg, hoursLater: 7)
        #expect(status == 503)
        #expect(body.contains("stale radar "), "\(body)")
        #expect(body.contains("stale lightning "), "\(body)")
        // pressure runs every 6 h: 7 h is within 2 x cadence (12 h), no alarm yet
        #expect(!body.contains("pressure"), "\(body)")
        let (late, lateBody) = try await call(repo, cfg, hoursLater: 13)
        #expect(late == 503 && lateBody.contains("stale pressure "), "\(lateBody)")
    }

    @Test func enabledLayerWithoutAnyDataAlarms() async throws {
        let (repo, cfg) = try await setup(layers: ["pressure", "lightning"])
        try await publish(repo, layer: "lightning", nominal: run0)
        let (status, body) = try await call(repo, cfg, hoursLater: 0)
        #expect(status == 503 && body == "no_data pressure\n", "\(body)")
    }

    @Test func disabledLayersAreIgnored() async throws {
        let (repo, cfg) = try await setup(layers: [])
        let (status, _) = try await call(repo, cfg, hoursLater: 1)
        #expect(status == 200)
    }

    /// The 6 Dec 2026 incident: ICON-D2 dead for days while the temperature alias fell back to the WMS layer and looked fine.
    @Test func deadD2LayerAlarmsEvenThoughTemperatureFallsBackToWms() async throws {
        let (repo, cfg) = try await setup(layers: ["temperature_wms", "temperature_d2", "dewpoint_d2"], temp: .icon_d2) { $0.temp.d2Params = ["td_2m"] }
        try await publish(repo, layer: "temperature_wms", nominal: run0)
        let (status, body) = try await call(repo, cfg, hoursLater: 1)
        #expect(status == 503)
        #expect(body.contains("no_data temperature_d2\n") && body.contains("no_data dewpoint_d2\n"), "\(body)")
        #expect(!body.contains("temperature_wms"), "\(body)")
    }
}
