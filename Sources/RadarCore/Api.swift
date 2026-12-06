import Foundation

public struct ApiResponse: Sendable {
    public var status: Int
    public var headers: [(String, String)]
    public var body: [UInt8]
}

public struct SlotCacheSnapshot: Codable, Sendable, Equatable {
    public let bytes: Int
    public let entries: Int
    public let maxBytes: Int
}

/// Byte-bounded LRU with single-flight loading. Entries are immutable by construction (ids never change content).
public actor SlotCache {
    private var items: [String: (blob: SlotBlob, tick: Int)] = [:]
    private var order = 0
    private var size = 0
    private var flights: [String: Task<SlotBlob?, Error>] = [:]
    private let maxBytes: Int
    public private(set) var dbReads = 0
    /// Negative cache: keys that were not found, with their expiry (short TTL, bounded), so that ids that do not exist cost no query per request.
    private var missing: [String: Date] = [:]
    private let missingTTL: TimeInterval
    private let missingMax: Int
    private let clock: @Sendable () -> Date
    private let stats: any StatsSink
    var missingCount: Int { missing.count }

    public init(maxBytes: Int, missingTTL: TimeInterval = 10, missingMax: Int = 2000, clock: @escaping @Sendable () -> Date = { Date() },
                stats: any StatsSink = NoStatsSink()) {
        self.maxBytes = maxBytes; self.missingTTL = missingTTL; self.missingMax = max(1, missingMax); self.clock = clock; self.stats = stats
    }

    private func rememberMissing(_ key: String) {
        let now = clock()
        if missing.count >= missingMax { missing = missing.filter { $0.value > now } }
        if missing.count >= missingMax { missing.removeAll() }
        missing[key] = now.addingTimeInterval(missingTTL)
    }

    func lookup(_ key: String) -> SlotBlob? {
        guard let entry = items[key] else { return nil }
        order += 1
        items[key] = (entry.blob, order)
        return entry.blob
    }

    func put(_ key: String, _ blob: SlotBlob) {
        if let old = items[key] { size -= old.blob.data.count }
        order += 1
        items[key] = (blob, order)
        size += blob.data.count
        while size > maxBytes, let oldest = items.min(by: { $0.value.tick < $1.value.tick }) {
            size -= oldest.value.blob.data.count
            items[oldest.key] = nil
            stats.record("cache_evict", label: oldest.key.hasPrefix("layer:") ? "layer" : "radar")
        }
    }

    /// Current fill level (gauge for the dashboard; per replica, not aggregated in the database).
    public func snapshot() -> SlotCacheSnapshot { SlotCacheSnapshot(bytes: size, entries: items.count, maxBytes: maxBytes) }

    public func contains(_ key: String) -> Bool { items[key] != nil }

    /// Operator "clear cache": `all`, `radar` (keys without the `layer:` prefix) or one layer id. Running loads finish normally;
    /// the negative cache goes with the entries.
    public func clear(scope: String) {
        func hit(_ key: String) -> Bool {
            switch scope {
            case "all": return true
            case "radar": return !key.hasPrefix("layer:")
            default: return key.hasPrefix("layer:\(scope)/")
            }
        }
        for key in items.keys where hit(key) { size -= items[key]?.blob.data.count ?? 0; items[key] = nil }
        for key in missing.keys where hit(key) { missing[key] = nil }
    }

    /// On a miss exactly one task reads the DB per key; concurrent requests await the same task.
    public func load(_ key: String, _ loader: @escaping @Sendable () async throws -> SlotBlob?) async throws -> SlotBlob? {
        let scope = key.hasPrefix("layer:") ? "layer" : "radar"
        if let hit = lookup(key) { stats.record("cache_hit", label: scope + ":memory"); return hit }
        if let until = missing[key] {
            if until > clock() { stats.record("cache_hit", label: scope + ":negative"); return nil }
            missing[key] = nil
        }
        if let flight = flights[key] { stats.record("cache_hit", label: scope + ":joined"); return try await flight.value }
        stats.record("cache_miss", label: scope + ":db")
        dbReads += 1
        let task = Task { try await loader() }
        flights[key] = task
        defer { flights[key] = nil }
        let blob = try await task.value
        if let blob { put(key, blob) } else { rememberMissing(key) }
        return blob
    }
}

/// Stateless HTTP API logic independent of the socket layer; no cookies, no access logs.
public final class Api: Sendable {
    public static let immutable = "public, max-age=31536000, immutable"
    public static let latest = "public, max-age=30, stale-while-revalidate=30"
    public static let history = "public, max-age=60, stale-while-revalidate=60"
    static let pageCSP = "default-src 'none'; style-src 'unsafe-inline'; base-uri 'none'; frame-ancestors 'none'"
    static let manifestTTL: TimeInterval = 5

    let repo: any Repo
    let configProvider: ConfigProvider
    var config: Config { configProvider() }
    let alive: @Sendable () -> Bool
    let clock: @Sendable () -> Date
    public let cache: SlotCache
    let push: PushApi
    private let manifestState = ManifestState()
    private let statusState = ManifestState()
    private let historyState = ManifestState()
    private let layerStates: [String: ManifestState] = Dictionary(uniqueKeysWithValues: (LayerCatalog.order + TempLayers.publicIDs).map { ($0, ManifestState()) })
    /// Short memo of the public -> internal resolution of the temperature layers (slot requests must not cost two queries each).
    private let aliasState = AliasState()

    actor AliasState {
        var memo: [String: (at: Date, internal: String?)] = [:]
        func get(_ id: String, now: Date, ttl: TimeInterval, build: () async throws -> String?) async throws -> String? {
            if let hit = memo[id], now.timeIntervalSince(hit.at) <= ttl { return hit.internal }
            let value = try await build()
            memo[id] = (now, value)
            return value
        }
    }

    /// Internal layer that serves a public temperature/humidity ID right now, nil = 404 (off, not enabled, no fresh data).
    func resolveTemperature(_ publicID: String) async throws -> String? {
        let repo = self.repo, config = self.config, now = clock()
        guard TempResolver.isEnabled(publicID: publicID, config: config) else { return nil }
        return try await aliasState.get(publicID, now: now, ttl: Self.manifestTTL) {
            var runs: [String: Date] = [:]
            for id in TempLayers.internalIDs where config.layers.contains(id) {
                if let run = try await repo.layerLatestPublished(layer: id) { runs[id] = run.nominal }
            }
            return TempResolver.resolve(publicID: publicID, config: config, latest: { runs[$0] }, now: now)
        }
    }

    /// Short memo with single-flight: concurrent requests share one build.
    actor ManifestState {
        var value: (at: Date, body: [UInt8]?)?
        var flight: Task<[UInt8]?, Error>?
        func get(now: Date, ttl: TimeInterval, build: @escaping @Sendable () async throws -> [UInt8]?) async throws -> [UInt8]? {
            if let value, now.timeIntervalSince(value.at) <= ttl { return value.body }
            if let flight { return try await flight.value }
            let task = Task { try await build() }
            flight = task
            defer { flight = nil }
            let body = try await task.value
            value = (now, body)
            return body
        }
    }

    public convenience init(repo: any Repo, config: Config, sender: (any ApnsSender)? = nil, alive: @escaping @Sendable () -> Bool = { true },
                            clock: @escaping @Sendable () -> Date = { Date() }, stats: any StatsSink = NoStatsSink()) {
        self.init(repo: repo, configProvider: ConfigProvider(config), sender: sender, alive: alive, clock: clock, stats: stats)
    }

    /// `restart` values (cache size, layers, push on/off) are read once here; `live` values are read per request from the provider.
    public init(repo: any Repo, configProvider: ConfigProvider, sender: (any ApnsSender)? = nil, alive: @escaping @Sendable () -> Bool = { true },
                clock: @escaping @Sendable () -> Date = { Date() }, stats: any StatsSink = NoStatsSink(), containerLimit: Int? = nil) {
        self.repo = repo; self.configProvider = configProvider; self.alive = alive; self.clock = clock
        // CACHE_MAX_MB is capped to what the container limit leaves next to base and ingest (radar OOM, 18 Nov 2026)
        cache = SlotCache(maxBytes: MemoryBudget.cacheBytes(configured: configProvider().cacheMaxBytes, containerLimit: containerLimit), clock: clock, stats: stats)
        push = PushApi(repo: repo, configProvider: configProvider, sender: sender, clock: clock, stats: stats)
    }

    static func etagMatches(_ header: String?, _ etag: String) -> Bool {
        guard let header else { return false }
        return header.split(separator: ",").contains { $0.trimmingCharacters(in: .whitespaces) == etag }
    }

    private func respond(headers: [(String, String)], body: [UInt8], ifNoneMatch: String?, etag: String) -> ApiResponse {
        var all = [("ETag", etag), ("X-Content-Type-Options", "nosniff")] + headers
        if Self.etagMatches(ifNoneMatch, etag) {
            all.removeAll { $0.0 == "Content-Type" }
            return ApiResponse(status: 304, headers: all, body: [])
        }
        return ApiResponse(status: 200, headers: all, body: body)
    }

    static func parseSlotRoute(_ path: String) -> (String, String)? {
        let prefix = "/v1/radar/"
        guard path.hasPrefix(prefix), path.hasSuffix(".webp") else { return nil }
        let parts = path.dropFirst(prefix.count).dropLast(5).split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, TimeUtil.fromID(String(parts[0])) != nil, TimeUtil.fromID(String(parts[1])) != nil else { return nil }
        return (String(parts[0]), String(parts[1]))
    }

    /// `/v1/layers/<layer>/latest.json` -> (layer, nil); `/v1/layers/<layer>/<run>/<slot>.webp` -> (layer, (run, slot)).
    static func parseLayerRoute(_ path: String) -> (layer: String, slot: (String, String)?)? {
        let prefix = "/v1/layers/"
        guard path.hasPrefix(prefix) else { return nil }
        let parts = path.dropFirst(prefix.count).split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard let layer = parts.first, LayerCatalog.specs[layer] != nil || TempLayers.isPublic(layer) else { return nil }
        if parts.count == 2, parts[1] == "latest.json" { return (layer, nil) }
        guard parts.count == 3, parts[2].hasSuffix(".webp") else { return nil }
        let slotID = String(parts[2].dropLast(5))
        guard TimeUtil.fromID(parts[1]) != nil, TimeUtil.fromID(slotID) != nil else { return nil }
        return (layer, (parts[1], slotID))
    }

    private static let notFound = ApiResponse(status: 404, headers: [("Cache-Control", "no-store")], body: [])

    /// Push registration routes (/v1/push/...); 404 when push is disabled or the path is unknown.
    public func handlePush(method: String, path: String, secret: String?, body: [UInt8]) async -> ApiResponse {
        await push.handle(method: method, path: path, secret: secret, body: body) ?? Self.notFound
    }

    /// Alert endpoint for an external uptime check (not for the container healthcheck: a dead source must not restart the service).
    /// 200 `ok` when every enabled layer has published data that is at most `max(6 h, 2 x publish cadence)` old; otherwise 503 with
    /// one line per layer: `stale <id> <minutes>` or `no_data <id>`. Internal temperature layers count individually, so a dead
    /// ICON-D2 layer is not hidden by the WMS fallback of the public `temperature` alias. Ids and minutes only.
    public static let sourceStaleFloorSeconds: TimeInterval = 6 * 3600

    func sourcesHealth() async throws -> ApiResponse {
        let config = self.config, now = clock()
        var lines: [String] = []
        func check(_ id: String, latest: PublishedRun?, cadence: Int) {
            guard let latest else { lines.append("no_data \(id)"); return }
            let age = now.timeIntervalSince(latest.publishedAt)
            if age > max(Self.sourceStaleFloorSeconds, 2 * Double(cadence)) { lines.append("stale \(id) \(Int(age / 60))") }
        }
        check("radar", latest: try await repo.latestPublished(), cadence: 300)
        for id in LayerCatalog.order where config.layers.contains(id) {
            guard let spec = LayerCatalog.specs[id] else { continue }
            if let variant = spec.tempVariant, !TempResolver.ingestAllowed(variant: variant, config: config) { continue }
            check(id, latest: try await repo.layerLatestPublished(layer: id), cadence: spec.publishCadenceSeconds(config))
        }
        let ok = lines.isEmpty
        return ApiResponse(status: ok ? 200 : 503, headers: [("Content-Type", "text/plain; charset=utf-8"), ("Cache-Control", "no-store")],
                           body: Array((ok ? "ok\n" : lines.joined(separator: "\n") + "\n").utf8))
    }

    /// Data-sparing diagnosis for operators: which layers are enabled, whether each has published data, push on/off.
    /// No secrets, no per-user data; helps to tell "layer not enabled" from "no data yet" (both answer 404 on the layer routes).
    func status() async throws -> ApiResponse {
        // Memoized like the manifests (single-flight, 5 s): the public endpoint costs a handful of queries per window, not per request.
        let body = try await statusState.get(now: clock(), ttl: Self.manifestTTL, build: { try await self.buildStatus() }) ?? []
        return ApiResponse(status: 200, headers: [("Content-Type", "application/json"), ("Cache-Control", "no-store"),
                                                  ("X-Content-Type-Options", "nosniff")], body: body)
    }

    /// Capability list of `/v1/status`: `warnings` with the ingest switch alone, `warnings_push` with push, ingest and warning push.
    func capabilities() -> [String] {
        var list = config.push.enabled ? ["regions", "live_activity", "live_activity_regions"] + (config.deviceLink.enabled ? ["device_link"] : []) : []
        if config.warn.ingestEnabled { list.append("warnings") }
        if config.warn.pushCapability(pushEnabled: config.push.enabled) { list.append("warnings_push") }
        return list
    }

    private func buildStatus() async throws -> [UInt8] {
        func iso(_ d: Date) -> String { TimeUtil.toISO(d) }
        var layers: [[String: Any]] = []
        // Temperature/humidity are reported with their public IDs (the internal storage IDs are not part of the contract).
        for id in ["radar"] + LayerCatalog.order.filter({ !TempLayers.isInternal($0) }) + TempLayers.publicIDs {
            let isPublicTemp = TempLayers.isPublic(id)
            let enabled = id == "radar" || (isPublicTemp ? TempResolver.isEnabled(publicID: id, config: config) : config.layers.contains(id))
            var entry: [String: Any] = ["id": id, "enabled": enabled, "has_data": false]
            if enabled {
                let run: PublishedRun?
                if id == "radar" { run = try await repo.latestPublished() }
                else if isPublicTemp { run = try await resolveTemperature(id).asyncFlatMap { try await repo.layerLatestPublished(layer: $0) } }
                else { run = try await repo.layerLatestPublished(layer: id) }
                if let run {
                    entry["has_data"] = true
                    entry["latest_run"] = run.runID
                    entry["published_at"] = iso(run.publishedAt)
                }
            }
            layers.append(entry)
        }
        var doc: [String: Any] = ["schema": 1, "revision": config.buildRevision ?? NSNull(), "push": config.push.enabled,
                                  "capabilities": capabilities(), "now": iso(clock()), "layers": layers]
        // Pairing window (decision 6.11.2026): read fresh from the shared state with every rebuild (memo of 5 s at most).
        if config.push.enabled, config.deviceLink.enabled, let end = try? await repo.pairingWindowEnd(now: clock()) {
            doc["device_link_window"] = ["ends_at": iso(end)]
        }
        return Array(try JSONSerialization.data(withJSONObject: doc, options: [.sortedKeys]))
    }

    public func handle(path rawPath: String, ifNoneMatch: String?, acceptLanguage: String? = nil) async throws -> ApiResponse {
        let path = rawPath.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? rawPath
        if path == "/healthz" {
            return alive()
                ? ApiResponse(status: 200, headers: [("Cache-Control", "no-store")], body: Array("ok\n".utf8))
                : ApiResponse(status: 503, headers: [], body: Array("stale\n".utf8))
        }
        if path == "/healthz/sources" { return try await sourcesHealth() }
        if path == "/v1/status" { return try await status() }
        if path == "/v1/warnings/active" {
            guard config.warn.ingestEnabled else { return WarnApi.error(404, "not_found") }
            return try await WarnApi.active(repo: repo, now: clock(), acceptLanguage: acceptLanguage)
        }
        if let page = LandingPage.route(path: path, info: config.site) {
            return respond(headers: page.headers, body: page.body, ifNoneMatch: ifNoneMatch, etag: page.etag)
        }
        if let html = SitePages.render(path: path, info: config.site) {
            let body = Array(html.utf8)
            var headers = [("Content-Type", "text/html; charset=utf-8"), ("Cache-Control", "public, max-age=3600"),
                           ("Referrer-Policy", "no-referrer"), ("Content-Security-Policy", Self.pageCSP)]
            if path.hasPrefix("/en/") { headers.append(("Content-Language", "en")) }
            return respond(headers: headers,
                           body: body, ifNoneMatch: ifNoneMatch, etag: "\"" + Hashing.sha256Hex(body).prefix(32) + "\"")
        }
        if path == "/v1/radar/latest.json" {
            let repo = self.repo, config = self.config
            guard let body = try await manifestState.get(now: clock(), ttl: Self.manifestTTL, build: {
                try await Manifest.build(repo: repo, config: config)
            }) else { return Self.notFound }
            let etag = "\"" + Hashing.sha256Hex(body).prefix(32) + "\""
            return respond(headers: [("Content-Type", "application/json"), ("Cache-Control", Self.latest)],
                           body: body, ifNoneMatch: ifNoneMatch, etag: etag)
        }
        if path == "/v1/radar/history.json" {
            let repo = self.repo, config = self.config
            guard let body = try await historyState.get(now: clock(), ttl: Self.manifestTTL, build: {
                try await Manifest.buildHistory(repo: repo, config: config)
            }) else { return Self.notFound }
            let etag = "\"" + Hashing.sha256Hex(body).prefix(32) + "\""
            return respond(headers: [("Content-Type", "application/json"), ("Cache-Control", Self.history)],
                           body: body, ifNoneMatch: ifNoneMatch, etag: etag)
        }
        if let (runID, slotID) = Self.parseSlotRoute(path) {
            let repo = self.repo
            guard let blob = try await cache.load("\(runID)/\(slotID)", { try await repo.getSlot(runID: runID, slotID: slotID) })
            else { return Self.notFound }
            return respond(headers: [("Content-Type", blob.contentType), ("Cache-Control", Self.immutable)],
                           body: blob.data, ifNoneMatch: ifNoneMatch, etag: "\"\(blob.sha256)\"")
        }
        if let route = Self.parseLayerRoute(path), let state = layerStates[route.layer] {
            let repo = self.repo, config = self.config
            let spec: LayerSpec
            if TempLayers.isPublic(route.layer) {
                // Public temperature/humidity ID: the active internal layer (source switch and fallback) serves it; the cache key is the internal one.
                guard let internalID = try await resolveTemperature(route.layer), let internalSpec = config.spec(for: internalID) else { return Self.notFound }
                spec = internalSpec
            } else if let plain = config.spec(for: route.layer), !TempLayers.isInternal(route.layer) {
                spec = plain
            } else {
                return Self.notFound
            }
            if let (runID, slotID) = route.slot {
                guard let blob = try await cache.load("layer:\(spec.id)/\(runID)/\(slotID)",
                                                      { try await repo.layerGetSlot(layer: spec.id, runID: runID, slotID: slotID) })
                else { return Self.notFound }
                return respond(headers: [("Content-Type", blob.contentType), ("Cache-Control", Self.immutable)],
                               body: blob.data, ifNoneMatch: ifNoneMatch, etag: "\"\(blob.sha256)\"")
            }
            guard let body = try await state.get(now: clock(), ttl: Self.manifestTTL, build: {
                try await LayerManifest.build(repo: repo, config: config, spec: spec)
            }) else { return Self.notFound }
            let etag = "\"" + Hashing.sha256Hex(body).prefix(32) + "\""
            return respond(headers: [("Content-Type", "application/json"), ("Cache-Control", Self.latest)],
                           body: body, ifNoneMatch: ifNoneMatch, etag: etag)
        }
        return Self.notFound
    }
}

extension Optional {
    fileprivate func asyncFlatMap<T>(_ transform: (Wrapped) async throws -> T?) async rethrows -> T? {
        guard let value = self else { return nil }
        return try await transform(value)
    }
}
