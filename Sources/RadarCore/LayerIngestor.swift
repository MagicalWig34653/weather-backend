import Foundation

public struct LayerTickResult: Sendable, Equatable {
    public var isLeader = false
    public var stored = 0
    public var failed = 0
    public var published: String?
    /// Fixed class of the last failure in this tick (`fetch`, `incomplete`, `invalid`, `unavailable`, `lease`, `other`); never data.
    public var failureClass: String?

    public static func classify(_ error: Error) -> String {
        if let image = error as? ImageError, case .invalid(let reason) = image { return reason.hasPrefix("incomplete") ? "incomplete" : "invalid" }
        if error is RunUnavailable { return "unavailable" }
        if error is LeaseLost { return "lease" }
        return "other"
    }
}

/// Ingest of one additional layer. Only the leader replica of a layer works (lease `layer:<id>`), one request at a time with a
/// pause between requests, bounded retries (the sources answer sporadically with HTTP 500 or XML errors) and a completeness
/// check before anything is published.
public final class LayerIngestor: Sendable {
    public static let leaderLeaseSeconds = 240
    public static let runLeaseSeconds = 150
    public static let maxSlotAttempts = 4
    public static let failCooldownSeconds = 150
    public static let slotsPerTick = 8
    /// Claims of one forecast run before it is given up (cooldown 300 s each, about 40 min): a run that the source completes
    /// late (slots appear one by one) must not be abandoned after two quick failures (Luftdruck gap, Nov 2026).
    public static let forecastMaxAttempts = 8
    public static let forecastRunInterval: TimeInterval = 6 * 3600
    public static let staleAfter: TimeInterval = 3600

    public let spec: LayerSpec
    let configProvider: ConfigProvider
    var config: Config { configProvider() }
    let repo: any Repo
    let fetch: Fetch
    let owner: String
    let sleep: @Sendable (Double) async -> Void
    let clock: @Sendable () -> Date
    let stats: any StatsSink
    /// ICON-D2 layers only: the regular grid the triangular fields are resampled to (tests use coarse ones).
    let d2Target: RegularGrid
    /// ICON-D2 layers only: resampling tables, shared by the three layers (tests pass their own).
    let d2Lookups: IconLookupCache
    /// Gate of the heavy conversions (process-wide by default; tests pass their own).
    let heavy: HeavyWork
    /// `radar_world` only: the source grid a NOAA file must have (tests use a coarse one).
    let noaaGrid: RainRateGrid

    public convenience init(spec: LayerSpec, config: Config, repo: any Repo, fetch: @escaping Fetch, owner: String,
                            sleep: @escaping @Sendable (Double) async -> Void = { try? await Task.sleep(nanoseconds: UInt64($0 * 1e9)) },
                            clock: @escaping @Sendable () -> Date = { Date() }, stats: any StatsSink = NoStatsSink(), d2Target: RegularGrid = .iconD2,
                            heavy: HeavyWork = .shared, noaaGrid: RainRateGrid = .product, d2Lookups: IconLookupCache = .shared) {
        self.init(spec: spec, configProvider: ConfigProvider(config), repo: repo, fetch: fetch, owner: owner, sleep: sleep, clock: clock, stats: stats,
                  d2Target: d2Target, heavy: heavy, noaaGrid: noaaGrid, d2Lookups: d2Lookups)
    }

    public init(spec: LayerSpec, configProvider: ConfigProvider, repo: any Repo, fetch: @escaping Fetch, owner: String,
                sleep: @escaping @Sendable (Double) async -> Void = { try? await Task.sleep(nanoseconds: UInt64($0 * 1e9)) },
                clock: @escaping @Sendable () -> Date = { Date() }, stats: any StatsSink = NoStatsSink(), d2Target: RegularGrid = .iconD2,
                heavy: HeavyWork = .shared, noaaGrid: RainRateGrid = .product, d2Lookups: IconLookupCache = .shared) {
        self.d2Target = d2Target; self.heavy = heavy; self.noaaGrid = noaaGrid; self.d2Lookups = d2Lookups
        self.spec = spec; self.configProvider = configProvider; self.repo = repo; self.fetch = fetch; self.owner = owner
        self.sleep = sleep; self.clock = clock; self.stats = stats
    }

    /// Class of the last tick that threw (for the log line of the loop).
    let lastFailure = PushGuarded<String?>(nil)
    public var failureClassOfLastError: String { lastFailure.withLock { $0 } ?? "other" }

    public var leaderName: String { "layer:\(spec.id)" }
    private var layer: String { spec.id }

    public func release() async { try? await repo.releaseLeader(name: leaderName, owner: owner) }

    /// Cells (of the 16 x 16 completeness grid) where the sun is below `darkBelowDegrees`: black is plausible there.
    static let darkBelowDegrees = 10.0

    func mayBeDark(slot: Date, grid: Int = 16) -> (Int, Int) -> Bool {
        let b = spec.bbox
        return { gx, gy in
            let x = b[0] + (Double(gx) + 0.5) / Double(grid) * (b[2] - b[0])
            let y = b[3] - (Double(gy) + 0.5) / Double(grid) * (b[3] - b[1])
            let p = RadarConstants.mercatorToWGS84(x: x, y: y)
            return SunElevation.degrees(lat: p.lat, lon: p.lon, at: slot) < Self.darkBelowDegrees
        }
    }

    /// Validates, checks completeness and converts to WebP; throws for XML/truncated/incomplete images.
    func convert(_ bytes: [UInt8], slot: Date) throws -> [UInt8] {
        let image = try ImagePipeline.validatePNG(bytes, width: spec.width(config), height: spec.height(config), sizeRange: 200...8_000_000)
        switch spec.completeness {
        case .none: break
        case .blackCells, .blackCellsInDaylight:
            let black = ImagePipeline.blackCells(image, mayBeDark: spec.completeness == .blackCellsInDaylight ? mayBeDark(slot: slot) : nil)
            guard black == 0 else { throw ImageError.invalid("incomplete image (\(black) black cells)") }
        }
        return try ImagePipeline.toWebP(image, lossless: spec.lossless, quality: spec.webpQuality)
    }

    /// OPERA bucket state: index into the URL list (0 = main, 1 = backup) that is tried first, and how many slots in a row were missing there.
    let operaState = PushGuarded<(active: Int, misses: Int)>((0, 0))
    static let operaMissesBeforeSwitch = 3

    /// One download and conversion. OPERA: one request per slot at the bucket that worked last (sticky). A missing file, an error or a
    /// file that is not the product counts as a miss; after 3 missed slots in a row (the loop goes back to older slots meanwhile) the
    /// other bucket is tried, also for the slot at hand. The other layers have one URL.
    func fetchAndConvert(url: String, slot: Date) async throws -> [UInt8] {
        if spec.provider == .noaa { return try await fetchNoaa(slot: slot) }
        guard spec.provider == .opera else {
            let bytes = try await fetch(url)
            return try await heavy.run { try convert(bytes, slot: slot) }
        }
        let cfg = config
        let sources = Opera.urls(slot: slot, primary: cfg.operaURL, backup: cfg.operaBackupURL)
        guard !sources.isEmpty else { throw RunUnavailable(description: "\(layer): no source configured") }
        func load(_ source: String) async throws -> [UInt8] {
            let file = try await fetch(source)
            // decode, reprojection and encode in one gated step: the composite (67 MB) and the RGBA buffers are freed before the next layer starts
            return try await heavy.run {
                let image = try OperaRender.image(file: file, bbox: spec.bbox, width: spec.width(cfg), noiseDBZ: cfg.operaNoiseDBZ)
                return try ImagePipeline.toWebP(image, lossless: spec.lossless, quality: spec.webpQuality, method: Opera.webpMethod)
            }
        }
        try Task.checkCancellation()
        let active = operaState.withLock { min($0.active, sources.count - 1) }
        do {
            let data = try await load(sources[active])
            operaState.withLock { $0.misses = 0 }
            return data
        } catch is CancellationError { throw CancellationError() } catch is LeaseLost { throw LeaseLost() } catch {
            let misses = operaState.withLock { state -> Int in state.misses += 1; return state.misses }
            guard misses >= Self.operaMissesBeforeSwitch, sources.count > 1 else { throw error }
            let other = (active + 1) % sources.count
            operaState.withLock { $0.active = other; $0.misses = 0 }
            do { return try await load(sources[other]) } catch is CancellationError { throw CancellationError() } catch {
                operaState.withLock { $0.misses = 1 }
                throw error
            }
        }
    }

    /// NOAA rain rate: list the hour of the slot, take the highest stage (GLB-5 = all five satellites). A slot younger than 30 minutes
    /// whose full version is still missing counts as a miss and is tried again on a later tick; an older one takes what there is.
    func fetchNoaa(slot: Date) async throws -> [UInt8] {
        let cfg = config
        try Task.checkCancellation()
        let listing = try await fetch(NoaaRain.listURL(base: cfg.noaaRainURL, slot: slot))
        guard let best = NoaaRain.candidates(listing: listing, slot: slot).first else { throw RunUnavailable(description: "\(layer): no file for slot") }
        if best.stage < NoaaRain.fullStage, clock().timeIntervalSince(slot) < NoaaRain.waitForFullSeconds {
            throw RunUnavailable(description: "\(layer): full version not yet available")
        }
        let file = try await fetch(NoaaRain.fileURL(base: cfg.noaaRainURL, key: best.key))
        // read, reduction, colouring and encode in one gated step (2048 px target, 117 M source cells), like OPERA
        return try await heavy.run {
            let image = try NoaaRainRender.image(file: file, bbox: spec.bbox, width: spec.width(cfg), grid: noaaGrid)
            return try ImagePipeline.toWebP(image, lossless: spec.lossless, quality: spec.webpQuality, method: NoaaRain.webpMethod)
        }
    }

    private func fetchWebP(url: String, slot: Date, attempts: Int, backoffs: [Double], before: () async throws -> Void) async throws -> [UInt8] {
        var last: Error?
        for attempt in 0..<attempts {
            try Task.checkCancellation()
            try await before()
            do {
                return try await fetchAndConvert(url: url, slot: slot)
            } catch is CancellationError {
                throw CancellationError()
            } catch is LeaseLost {
                throw LeaseLost()
            } catch {
                last = error
                if attempt + 1 < attempts { await sleep(backoffs[min(attempt, backoffs.count - 1)] * (1 + Double.random(in: 0..<0.5))) }
            }
        }
        throw RunUnavailable(description: "\(layer) fetch failed: \(last.map { String(describing: type(of: $0)) } ?? "unknown")")
    }

    private func keepLeadership() async throws {
        guard try await repo.acquireLeader(name: leaderName, owner: owner, leaseSeconds: Self.leaderLeaseSeconds) else { throw LeaseLost() }
    }

    private func ref(_ runID: String, _ slot: Date, _ index: Int) -> SlotRef {
        SlotRef(runID: runID, slotID: TimeUtil.toID(slot), slotIndex: index, slotTime: slot)
    }

    /// Lag (nominal slot/run time to availability) and duration (claim to publish) of one published run.
    private func recordPublished(nominal: Date, started: Date) {
        let now = clock()
        stats.observe("ingest_lag", key: layer, seconds: now.timeIntervalSince(nominal))
        stats.observe("ingest_dur", key: layer, seconds: now.timeIntervalSince(started))
    }

    // MARK: observation (one run per slot)

    /// Newest slot that may be fetched: EUMETView from its capabilities (a future TIME answers 502), DWD from a fixed delay.
    func newestSlot() async throws -> Date? {
        if let url = LayerSources.capabilitiesURL(spec: spec, config: config) {
            var last: Error?
            for attempt in 0..<3 {
                do {
                    let bytes = try await fetch(url)
                    guard let name = spec.capsLayer,
                          let latest = LayerSources.latestSlot(capabilities: bytes, layerName: name)
                            ?? LayerSources.latestSlot(capabilities: bytes, layerName: spec.wmsLayer) else {
                        throw RunUnavailable(description: "\(layer): no time dimension in capabilities")
                    }
                    return TimeUtil.floor(latest, to: spec.stepSeconds)
                } catch is CancellationError { throw CancellationError() } catch {
                    last = error
                    if attempt < 2 { await sleep(3) }
                }
            }
            throw last ?? RunUnavailable(description: "\(layer): capabilities")
        }
        return TimeUtil.floor(clock().addingTimeInterval(-spec.availabilityDelay), to: spec.stepSeconds)
    }

    public func tickObservation() async throws -> LayerTickResult {
        var result = LayerTickResult()
        guard try await repo.acquireLeader(name: leaderName, owner: owner, leaseSeconds: Self.leaderLeaseSeconds) else { return result }
        result.isLeader = true
        guard let newest = try await newestSlot() else { return result }
        let hours = config.historyHours(for: spec)
        // Backfill only as far as the source reaches (`sourceHistoryHours`); older slots are a known gap, not requested again and again.
        let count = Int(Double(config.backfillHours(for: spec)) * 3600 / spec.stepSeconds)
        let oldest = newest.addingTimeInterval(-Double(count) * spec.stepSeconds)
        let have = Set(try await repo.layerFirstSlots(layer: layer, since: oldest, before: newest.addingTimeInterval(spec.stepSeconds)).map(\.slotTime))
        var budget = Self.slotsPerTick
        var inARow = 0
        for i in 0...count {
            let slot = newest.addingTimeInterval(-Double(i) * spec.stepSeconds)
            if have.contains(slot) { continue }
            guard budget > 0, inARow < 3 else { break }
            let runID = TimeUtil.toID(slot)
            guard try await repo.layerTryClaim(layer: layer, runID: runID, nominal: slot, owner: owner,
                                               leaseSeconds: Self.runLeaseSeconds, maxAttempts: spec.maxAttempts) else { continue }
            budget -= 1
            let started = clock()
            do {
                let url = LayerSources.mapURL(spec: spec, config: config, run: slot, slot: slot)
                let data = try await fetchWebP(url: url, slot: slot, attempts: 2, backoffs: [3]) {
                    try await self.keepLeadership()
                    guard try await self.repo.layerRenew(layer: self.layer, runID: runID, owner: self.owner, leaseSeconds: Self.runLeaseSeconds)
                    else { throw LeaseLost() }
                }
                try await repo.layerPutSlot(layer: layer, ref(runID, slot, 0), contentType: Manifest.contentType, data: data)
                guard try await repo.layerPublish(layer: layer, runID: runID, owner: owner, expectedSlots: 1) else { throw LeaseLost() }
                result.stored += 1; inARow = 0
                result.published = runID
                recordPublished(nominal: slot, started: started)
            } catch is LeaseLost {
                break
            } catch is CancellationError {
                try? await repo.layerFail(layer: layer, runID: runID, owner: owner, cooldownSeconds: 0)
                throw CancellationError()
            } catch {
                try? await repo.layerFail(layer: layer, runID: runID, owner: owner, cooldownSeconds: Self.failCooldownSeconds)
                result.failed += 1; inARow += 1
                result.failureClass = LayerTickResult.classify(error)
            }
            await sleep(config.layerPauseSeconds)
        }
        let keepSince = newest.addingTimeInterval(-(Double(hours) * 3600 + spec.stepSeconds))
        _ = try? await repo.layerRetain(layer: layer, keepNewest: 1, keepSince: keepSince, staleAfter: Self.staleAfter)
        return result
    }

    // MARK: forecast (one run per reference time)

    public func tickForecast() async throws -> LayerTickResult {
        var result = LayerTickResult()
        guard try await repo.acquireLeader(name: leaderName, owner: owner, leaseSeconds: Self.leaderLeaseSeconds) else { return result }
        result.isLeader = true
        let newest = TimeUtil.floor(clock(), to: Self.forecastRunInterval)
        for run in [newest, newest.addingTimeInterval(-Self.forecastRunInterval)] {
            let runID = TimeUtil.toID(run)
            if try await repo.layerIsPublished(layer: layer, runID: runID) { break }
            switch try await processForecast(run: run, result: &result) {
            case .published: result.published = runID; return result
            case .unavailable: continue
            case .busy: return result
            }
        }
        return result
    }

    enum ForecastOutcome { case published, unavailable, busy }

    func processForecast(run: Date, result: inout LayerTickResult) async throws -> ForecastOutcome {
        let runID = TimeUtil.toID(run)
        let started = clock()
        let slots = (0...config.forecastHours(for: spec)).map { run.addingTimeInterval(Double($0) * spec.stepSeconds) }
        func url(_ slot: Date) -> String { LayerSources.mapURL(spec: spec, config: config, run: run, slot: slot) }
        // Probe slot 0 before claiming: a reference time that the source does not offer yet answers with an XML error.
        let first: [UInt8]
        do {
            first = try await fetchWebP(url: url(slots[0]), slot: slots[0], attempts: 2, backoffs: [3]) { try await self.keepLeadership() }
        } catch is RunUnavailable { result.failed += 1; result.failureClass = "unavailable"; return .unavailable }
        guard try await repo.layerTryClaim(layer: layer, runID: runID, nominal: run, owner: owner,
                                           leaseSeconds: Self.runLeaseSeconds, maxAttempts: Self.forecastMaxAttempts) else { return .busy }
        do {
            try await repo.layerPutSlot(layer: layer, ref(runID, slots[0], 0), contentType: Manifest.contentType, data: first)
            result.stored += 1
            for (index, slot) in slots.enumerated().dropFirst() {
                await sleep(config.layerPauseSeconds)
                let data = try await fetchWebP(url: url(slot), slot: slot, attempts: 5, backoffs: [3, 6, 12, 20]) {
                    try await self.keepLeadership()
                    guard try await self.repo.layerRenew(layer: self.layer, runID: runID, owner: self.owner, leaseSeconds: Self.runLeaseSeconds)
                    else { throw LeaseLost() }
                }
                try await repo.layerPutSlot(layer: layer, ref(runID, slot, index), contentType: Manifest.contentType, data: data)
                result.stored += 1
            }
            guard try await repo.layerPublish(layer: layer, runID: runID, owner: owner, expectedSlots: slots.count) else { throw LeaseLost() }
        } catch is LeaseLost {
            return .busy
        } catch is CancellationError {
            try? await repo.layerFail(layer: layer, runID: runID, owner: owner, cooldownSeconds: 0)
            throw CancellationError()
        } catch {
            try? await repo.layerFail(layer: layer, runID: runID, owner: owner, cooldownSeconds: 300)
            result.failed += 1
            result.failureClass = LayerTickResult.classify(error)
            throw error
        }
        // The newest runs stay complete, older runs keep the valid times they were current for (the past of the model maps, HISTORY_HOURS).
        _ = try? await repo.layerRetainPast(layer: layer, keepNewest: config.pressureRetentionRuns,
                                            pastHours: config.historyHours(for: spec), staleAfter: Self.staleAfter)
        recordPublished(nominal: run, started: started)
        return .published
    }

    public func tick() async throws -> LayerTickResult {
        // Temperature layers: TEMP_SOURCE is read per tick (live); a closed gate costs no request and no lease.
        if let variant = spec.tempVariant, !TempResolver.ingestAllowed(variant: variant, config: config) { return LayerTickResult() }
        do {
            let result = spec.tempVariant == .d2 ? try await tickIcon2D()
                : spec.kind == .forecast ? try await tickForecast() : try await tickObservation()
            if result.published != nil { stats.record("ingest_run", label: "\(spec.id):ok") }
            if result.failed > 0 { stats.record("ingest_run", label: "\(spec.id):missed", by: result.failed) }
            return result
        } catch {
            if !(error is CancellationError) { stats.record("ingest_run", label: "\(spec.id):error") }
            lastFailure.withLock { $0 = LayerTickResult.classify(error) }
            throw error
        }
    }
}

/// Manifest of one additional layer: /v1/layers/<layer>/latest.json (schema 1). Paths are relative to /v1/layers/<layer>/.
public enum LayerManifest {
    public static func build(repo: any Repo, config: Config, spec: LayerSpec) async throws -> [UInt8]? {
        guard let latest = try await repo.layerLatestPublished(layer: spec.id) else { return nil }
        var entries: [String] = []
        var tail: String
        let hours = config.historyHours(for: spec)
        let step = spec.stepSeconds
        switch spec.kind {
        case .forecast:
            let slots = try await repo.layerPublishedSlots(layer: spec.id, runID: latest.runID)
            entries = slots.map { entry($0, kind: $0.slotTime == latest.nominal ? "analysis" : "forecast") }
            let horizon = Int((slots.last?.slotTime.timeIntervalSince(latest.nominal) ?? 0) / 60)
            // Past valid times (additive): from earlier runs, per valid time the newest run that was already running then.
            // `slots` stays the newest run only, so an app that knows nothing about `past_slots` sees what it always saw.
            let past = try await repo.layerPastSlots(layer: spec.id, since: latest.nominal.addingTimeInterval(-Double(hours) * 3600), before: latest.nominal)
            let grid = (1...(hours * 3600 / Int(step))).reversed().map { latest.nominal.addingTimeInterval(-Double($0) * step) }
            let oldest = past.first?.slotTime ?? slots.first?.slotTime
            tail = "\"forecast_horizon_minutes\":\(horizon),\"history_hours\":\(hours),"
                + "\"history\":\(Manifest.historyJSON(hours: hours, grid: grid, present: past.map(\.slotTime), oldest: oldest, step: step)),"
                + "\"past_slots\":[\(past.map { entry($0, kind: $0.slotIndex == 0 ? "analysis" : "forecast") }.joined(separator: ","))],"
        case .observation:
            let since = latest.nominal.addingTimeInterval(-Double(hours) * 3600)
            let slots = try await repo.layerFirstSlots(layer: spec.id, since: since, before: latest.nominal.addingTimeInterval(step))
            entries = slots.map { entry($0, kind: "observation") }
            let grid = (0...(hours * 3600 / Int(step))).reversed().map { latest.nominal.addingTimeInterval(-Double($0) * step) }
            tail = "\"history_hours\":\(hours),"
                + "\"history\":\(Manifest.historyJSON(hours: hours, grid: grid, present: slots.map(\.slotTime), oldest: slots.first?.slotTime, step: step)),"
        }
        let year = TimeUtil.year(of: latest.publishedAt)
        var json = "{\"schema\":1,\"layer\":\(Manifest.jsonString(spec.publicID ?? spec.id)),\"title\":\(Manifest.jsonString(spec.title)),"
            + "\"kind\":\"\(spec.kind.rawValue)\",\"run\":\(Manifest.jsonString(latest.runID)),"
            + "\"reference_time\":\(Manifest.jsonString(TimeUtil.toISO(latest.nominal))),"
            + "\"generated_at\":\(Manifest.jsonString(TimeUtil.toISO(latest.publishedAt))),"
            + "\"step_minutes\":\(spec.stepMinutes),\(tail)"
            + "\"image\":\(Manifest.imageJSON(bbox: spec.bbox, width: spec.width(config), height: spec.height(config))),\"slots\":[\(entries.joined(separator: ","))],"
            + "\"attribution\":\(Manifest.jsonString(spec.attribution(year: year))),"
            + "\"modification_notice\":\(Manifest.jsonString(spec.modificationNotice))"
        if let source = spec.source { json += ",\"source\":\(Manifest.jsonString(source))" }
        if let scale = spec.scaleID { json += ",\"scale\":\(Manifest.jsonString(scale))" }
        if let legend = spec.legend(config) {
            json += ",\"legend\":{\"url\":\(Manifest.jsonString(legend.url)),\"width\":\(legend.width),\"height\":\(legend.height)}"
        }
        return Array((json + "}\n").utf8)
    }

    private static func entry(_ ref: SlotRef, kind: String) -> String {
        "{\"time\":\(Manifest.jsonString(TimeUtil.toISO(ref.slotTime))),\"kind\":\"\(kind)\","
            + "\"path\":\(Manifest.jsonString(Manifest.slotPath(runID: ref.runID, slotID: ref.slotID)))}"
    }
}
