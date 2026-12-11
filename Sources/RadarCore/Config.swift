import Foundation

public enum RadarConstants {
    /// Germany in EPSG:3857 (approx. 5.5-15.6 E, 47.0-55.1 N), as measured in docs/decisions.md.
    public static let bbox: [Double] = [612257.0, 5942074.0, 1736584.0, 7381298.0]
    public static let layer = "dwd:Niederschlagsradar"
    public static let attribution = "Quelle: Deutscher Wetterdienst"
    public static let modificationNotice = "Datenbasis: Deutscher Wetterdienst, Rasterdaten bildlich wiedergegeben"

    /// Europe in EPSG:3857 (25 W-45 E, 30-72 N): Atlantic west of Ireland to the Volga, North Africa's coast to
    /// northern Scandinavia (Canaries excluded). 2048 px wide gives 2048 x 2168 (about 2.4 km per pixel at 50 N).
    public static let europeBBox: [Double] = [-2782987.0, 3503550.0, 5009377.0, 11753185.0]

    public static func imageHeight(width: Int) -> Int { imageHeight(width: width, bbox: bbox) }

    public static func imageHeight(width: Int, bbox: [Double]) -> Int {
        Int(((Double(width) * (bbox[3] - bbox[1]) / (bbox[2] - bbox[0]))).rounded(.toNearestOrEven))
    }

    public static func mercatorToWGS84(x: Double, y: Double) -> (lon: Double, lat: Double) {
        let radius = 6378137.0
        let lon = x / radius * 180 / .pi
        let lat = (2 * atan(exp(y / radius)) - .pi / 2) * 180 / .pi
        return (lon, lat)
    }
}

/// Request limits of the push API (per replica, per window; in memory). Defaults are the former constants of `PushApi`.
public struct PushRateLimits: Sendable, Equatable {
    /// Requests per installation and minute.
    public var perInstallation = 60
    /// Registrations (PUT installation) per minute and replica.
    public var globalRegistration = 600
    /// All push requests per minute and replica, counted before any lookup.
    public var globalRequest = 3000
    /// Failed authentications per installation id and minute.
    public var failedAuth = 10
    /// Test notifications per installation and hour.
    public var testPerHour = 3
    public init() {}
}

/// Operator device linking (docs/dashboard-insights-plan.md 4). Environment only for now (not in the dashboard register: the deploy
/// tables are checked against it). Off by default; needs push.
public struct DeviceLinkSettings: Sendable, Equatable {
    public var enabled = false
    /// `DEVICE_LINK_ENABLED` was set to `false` explicitly (unset or empty is not enough): only then may the janitor remove links.
    public var explicitlyDisabled = false
    /// `DEVICE_LINK_BUNDLE_ID`; empty = base of `APNS_TOPIC`.
    public var bundleID = ""
    /// `DEVICE_LINK_ALLOWED_ENVS`: AppTransaction `receiptType` values accepted (default `Sandbox` = TestFlight). `Production` is never accepted.
    public var allowedEnvironments: Set<String> = ["Sandbox"]
    public var maxAgeHours = 24
    public var maxDevices = 3
    /// 0 = a link never expires (decision 6.11.2026).
    public var ttlDays = 0
    public var staleDays = 14
    /// `DEVICE_LINK_REQUIRE_TESTFLIGHT` (default false): additionally demand the AppTransaction proof for link codes (old contract).
    public var requireTestFlight = false
    /// `DEVICE_LINK_WINDOW_MINUTES`: default length of the pairing window the operator opens in the dashboard (1 to 15).
    public var windowMinutes = 5
    public init() {}
}

/// Optional server push (rain-start notifications). Disabled by default; the radar service does not need it.
public struct PushSettings: Sendable {
    public var enabled = false
    /// Contents of the `.p8` key (from `APNS_KEY_FILE`, a Swarm secret); never logged.
    public var keyPEM = ""
    public var keyID = ""
    public var teamID = ""
    public var topic = ""
    /// Environments the sender may use (`APNS_ENV`: sandbox, production or both).
    public var environments: Set<PushEnvironment> = [.production]
    /// Server-wide caps (`PUSH_MAX_INSTALLATIONS`, `PUSH_MAX_SUBSCRIPTIONS`, `PUSH_MAX_REGION_CELLS`); new installations get `503 server_full` beyond them.
    public var maxInstallations = 100_000
    public var regionLimits = RegionLimits()
    public var rateLimits = PushRateLimits()
    public init() {}
}

/// Official weather warnings (DWD CAP). Both switches are off by default and read from the environment only.
/// `ingestEnabled` (`WARN_INGEST_ENABLED`): leader loads the feed, `/v1/warnings/active` answers, capability `warnings`.
/// `pushEnabled` (`WARN_PUSH_ENABLED`): warning subscriptions and warning pushes; capability `warnings_push` needs push and ingest as well.
public struct WarnSettings: Sendable, Equatable {
    public var ingestEnabled = false
    public var pushEnabled = false
    public init() {}
    /// Capability `warnings_push`: all three switches.
    public func pushCapability(pushEnabled serverPush: Bool) -> Bool { serverPush && ingestEnabled && pushEnabled }
}

public struct ConfigError: Error, CustomStringConvertible {
    public let description: String
}

/// Configuration from environment variables (no secrets are needed in stage 1).
public struct Config: Sendable {
    public var dbHost = "127.0.0.1"
    public var dbPort = 3306
    public var dbName = "showernow"
    public var dbUser = "showernow"
    public var dbPassword = ""
    public var dbPoolSize = 4
    public var httpPort = 8080
    public var cacheMaxBytes = 64 * 1024 * 1024
    public var leaseSeconds = 150
    public var maxRunAttempts = 2
    public var wmsURL = "https://maps.dwd.de/geoserver/ows"
    /// Raw RV composites, used when the WMS fails or is too slow.
    public var rvURL = RvRender.defaultBaseURL
    public var width = 1024
    public var retentionRuns = 16
    /// How much past is kept, backfilled and served for ALL maps (`HISTORY_HOURS`: 48 or 72, decision 19 Nov 2026): the radar analysis
    /// slots (history.json), every observation layer and the past valid times of the model layers. The forecast horizon is separate.
    public var historyHours = 48
    /// The only values `HISTORY_HOURS` may take.
    public static let historyHoursChoices = [48, 72]
    public var workers = 3
    public var availabilityDelaySeconds = 200.0
    public var jitterSeconds = 20.0
    public var requestTimeoutSeconds = 30.0
    public var userAgent = "ShowerNow-radar-ingest/1.0"
    public var migrationsDirectory = "migrations"
    public var site = SiteInfo()
    /// Additional layers (`LAYERS`); the radar always runs. Default: none.
    public var layers: [String] = []
    /// Temperature and humidity layers (`TEMP_*`); `LAYERS` with `temperature` is the main switch, `TEMP_SOURCE` (live) the source.
    public var temp = TempConfig()
    public var eumetsatWMSURL = "https://view.eumetsat.int/geoserver/wms"
    /// Hours of ICON forecast per pressure run (`PRESSURE_FORECAST_HOURS`, 1-168).
    public var pressureForecastHours = 48
    public var pressureRetentionRuns = 2
    /// OPERA composite (`radar_eu`): main bucket, backup bucket (tried when the main one has no file), noise threshold in dBZ.
    public var operaURL = Opera.defaultBaseURL
    public var operaBackupURL = Opera.defaultBackupURL
    public var operaNoiseDBZ = Opera.defaultNoiseDBZ
    /// NOAA rain rate (`radar_world`): bucket URL (only tests change it).
    public var noaaRainURL = NoaaRain.defaultBaseURL
    /// Hours of ICON forecast per Europe pressure run (`PRESSURE_EU_FORECAST_HOURS`, 1-168); the image is 4.3x larger.
    public var pressureEUForecastHours = 24
    /// Pause between two requests of one additional layer (all of them go to few hosts; one request at a time).
    public var layerPauseSeconds = 2.0
    public var push = PushSettings()
    public var deviceLink = DeviceLinkSettings()
    public var warn = WarnSettings()
    /// Commit the image was built from (`BUILD_REVISION`, hex, at most 40 characters); shown by `/v1/status` only.
    public var buildRevision: String?

    public init() {}

    public var height: Int { RadarConstants.imageHeight(width: width) }

    /// Secret from NAME_FILE (Swarm secret, preferred) or NAME; never logged.
    static func secret(_ env: [String: String], _ name: String, _ fallback: String) throws -> String {
        if let path = env["\(name)_FILE"], !path.isEmpty {
            let text: String
            do { text = try String(contentsOfFile: path, encoding: .utf8) } catch {
                // Clear operator hint instead of a bare Foundation error; neither the path content nor the error text is echoed.
                let hint = name == "APNS_KEY" ? "Secret apns_key gemountet? (stack.yaml hängt es immer ein)"
                    : name == "DB_PASSWORD" ? "Secret db_password gemountet?" : "Secret gemountet?"
                throw ConfigError(description: "\(name)_FILE nicht lesbar: \(hint)")
            }
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return env[name] ?? fallback
    }

    /// An empty variable counts as unset (deploy files pass `KEY: ${KEY:-}` through, see docs/dashboard-plan.md 5.1).
    public static func fromEnvironment(_ environment: [String: String] = ProcessInfo.processInfo.environment) throws -> Config {
        let env = environment.filter { !$0.value.isEmpty }
        var c = Config()
        func int(_ key: String, _ fallback: Int) throws -> Int {
            guard let raw = env[key] else { return fallback }
            guard let value = Int(raw) else { throw ConfigError(description: "\(key) must be an integer") }
            return value
        }
        func double(_ key: String, _ fallback: Double) throws -> Double {
            guard let raw = env[key] else { return fallback }
            guard let value = Double(raw) else { throw ConfigError(description: "\(key) must be a number") }
            return value
        }
        c.dbHost = env["DB_HOST"] ?? c.dbHost
        c.dbPort = try int("DB_PORT", c.dbPort)
        c.dbName = env["DB_NAME"] ?? c.dbName
        c.dbUser = env["DB_USER"] ?? c.dbUser
        c.dbPassword = try secret(env, "DB_PASSWORD", c.dbPassword)
        c.dbPoolSize = try int("DB_POOL_SIZE", c.dbPoolSize)
        c.httpPort = try int("HTTP_PORT", c.httpPort)
        c.cacheMaxBytes = Int(try double("CACHE_MAX_MB", Double(c.cacheMaxBytes) / 1_048_576) * 1_048_576)
        c.wmsURL = env["WMS_URL"] ?? c.wmsURL
        c.width = try int("IMAGE_WIDTH", c.width)
        c.retentionRuns = try int("RETENTION_RUNS", c.retentionRuns)
        // Before 19 Nov 2026 any value from 1 to 72 was valid: an old value is rounded up to the next allowed one instead of failing the
        // start (`environmentNotices` reports it); anything else is caught by `validated()`.
        let requestedHistory = try int("HISTORY_HOURS", c.historyHours)
        guard requestedHistory >= 1 else { throw ConfigError(description: "HISTORY_HOURS must be 48 or 72") }
        c.historyHours = Config.historyHoursChoices.first { $0 >= requestedHistory } ?? requestedHistory
        c.workers = try int("FETCH_WORKERS", c.workers)
        c.availabilityDelaySeconds = try double("AVAILABILITY_DELAY_SECONDS", c.availabilityDelaySeconds)
        c.jitterSeconds = try double("JITTER_SECONDS", c.jitterSeconds)
        c.requestTimeoutSeconds = try double("REQUEST_TIMEOUT_SECONDS", c.requestTimeoutSeconds)
        c.userAgent = env["USER_AGENT"] ?? c.userAgent
        c.eumetsatWMSURL = env["EUMETSAT_WMS_URL"] ?? c.eumetsatWMSURL
        c.operaURL = env["OPERA_URL"] ?? c.operaURL
        c.operaBackupURL = env["OPERA_BACKUP_URL"] ?? c.operaBackupURL
        c.operaNoiseDBZ = try double("OPERA_NOISE_DBZ", c.operaNoiseDBZ)
        c.noaaRainURL = env["NOAA_RAIN_URL"] ?? c.noaaRainURL
        guard (-10...20).contains(c.operaNoiseDBZ) else { throw ConfigError(description: "OPERA_NOISE_DBZ must be between -10 and 20") }
        c.pressureForecastHours = try int("PRESSURE_FORECAST_HOURS", c.pressureForecastHours)
        c.pressureRetentionRuns = try int("PRESSURE_RETENTION_RUNS", c.pressureRetentionRuns)
        c.pressureEUForecastHours = try int("PRESSURE_EU_FORECAST_HOURS", c.pressureEUForecastHours)
        c.layerPauseSeconds = try double("LAYER_PAUSE_SECONDS", c.layerPauseSeconds)
        c.layers = try LayerCatalog.parse(env["LAYERS"])
        for key in TempConfig.keys { if let raw = env[key] { try c.temp.apply(key: key, raw: raw) } }
        c.migrationsDirectory = env["MIGRATIONS_DIR"] ?? c.migrationsDirectory
        func text(_ key: String) -> String { String((env[key] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).prefix(500)) }
        c.site.operatorName = text("OPERATOR_NAME")
        c.site.operatorAddress = text("OPERATOR_ADDRESS")
        c.site.operatorEmail = text("OPERATOR_EMAIL")
        c.site.proxyLogNote = text("PROXY_LOG_NOTE")
        c.site.appStoreURL = text("APP_STORE_URL")
        c.site.testflightURL = text("TESTFLIGHT_URL")
        c.site.englishEnabled = (env["SITE_EN_ENABLED"] ?? "").lowercased() == "true"
        if let rev = env["BUILD_REVISION"]?.lowercased(), !rev.isEmpty, rev.count <= 40, rev.allSatisfy({ $0.isHexDigit }) {
            c.buildRevision = String(rev.prefix(12))
        }
        c.push.enabled = (env["PUSH_ENABLED"] ?? "").lowercased() == "true"
        if let raw = env["APNS_ENV"], !raw.isEmpty {
            switch raw.lowercased() {
            case "sandbox": c.push.environments = [.sandbox]
            case "production": c.push.environments = [.production]
            case "both": c.push.environments = [.sandbox, .production]
            default: throw ConfigError(description: "APNS_ENV must be sandbox, production or both")
            }
        }
        func positive(_ key: String, _ fallback: Int) throws -> Int {
            let value = try int(key, fallback)
            guard value >= 1 else { throw ConfigError(description: "\(key) must be at least 1") }
            return value
        }
        c.push.maxInstallations = try positive("PUSH_MAX_INSTALLATIONS", c.push.maxInstallations)
        c.push.regionLimits.maxSubscriptionsServerwide = try positive("PUSH_MAX_SUBSCRIPTIONS", c.push.regionLimits.maxSubscriptionsServerwide)
        c.push.regionLimits.maxCellsServerwide = try positive("PUSH_MAX_REGION_CELLS", c.push.regionLimits.maxCellsServerwide)
        c.push.regionLimits.maxLiveActivitySubscriptions = try positive("PUSH_MAX_ACTIVITY_SUBSCRIPTIONS", c.push.regionLimits.maxLiveActivitySubscriptions)
        // Read even while push is off, so that a dashboard value for PUSH_ENABLED can use them (the key itself only when enabled).
        c.push.keyID = text("APNS_KEY_ID")
        c.push.teamID = text("APNS_TEAM_ID")
        c.push.topic = text("APNS_TOPIC")
        func ranged(_ key: String, _ fallback: Int, _ range: ClosedRange<Int>) throws -> Int {
            let value = try int(key, fallback)
            guard range.contains(value) else { throw ConfigError(description: "\(key) must be between \(range.lowerBound) and \(range.upperBound)") }
            return value
        }
        c.push.rateLimits.perInstallation = try ranged("PUSH_RATE_PER_INSTALLATION", c.push.rateLimits.perInstallation, 10...600)
        c.push.rateLimits.globalRegistration = try ranged("PUSH_RATE_GLOBAL_REGISTRATIONS", c.push.rateLimits.globalRegistration, 60...6000)
        c.push.rateLimits.globalRequest = try ranged("PUSH_RATE_GLOBAL_REQUESTS", c.push.rateLimits.globalRequest, 300...30000)
        c.push.rateLimits.failedAuth = try ranged("PUSH_RATE_FAILED_AUTH", c.push.rateLimits.failedAuth, 3...60)
        c.push.rateLimits.testPerHour = try ranged("PUSH_TEST_LIMIT_PER_HOUR", c.push.rateLimits.testPerHour, 1...10)
        c.push.regionLimits.maxRegionsPerInstallation = try ranged("PUSH_MAX_REGIONS_PER_INSTALLATION", c.push.regionLimits.maxRegionsPerInstallation, 1...10)
        c.push.regionLimits.maxCellsPerInstallation = try ranged("PUSH_MAX_CELLS_PER_INSTALLATION", c.push.regionLimits.maxCellsPerInstallation, 500...50000)
        if c.push.enabled { c.push.keyPEM = try secret(env, "APNS_KEY", "") }
        c.warn.ingestEnabled = (env["WARN_INGEST_ENABLED"] ?? "").lowercased() == "true"
        c.warn.pushEnabled = (env["WARN_PUSH_ENABLED"] ?? "").lowercased() == "true"
        c.site.warnPushEnabled = c.push.enabled && c.warn.pushEnabled
        let linkSwitch = (env["DEVICE_LINK_ENABLED"] ?? "").lowercased()
        c.deviceLink.enabled = linkSwitch == "true"
        c.deviceLink.explicitlyDisabled = linkSwitch == "false"
        c.deviceLink.bundleID = text("DEVICE_LINK_BUNDLE_ID")
        if let raw = env["DEVICE_LINK_ALLOWED_ENVS"] {
            let values = Set(raw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty })
            guard !values.isEmpty, values.isSubset(of: ["Sandbox", "Xcode", "LocalTesting"]) else {
                throw ConfigError(description: "DEVICE_LINK_ALLOWED_ENVS must list Sandbox, Xcode or LocalTesting (Production is never accepted)")
            }
            c.deviceLink.allowedEnvironments = values
        }
        c.deviceLink.maxAgeHours = try ranged("DEVICE_LINK_MAX_AGE_HOURS", c.deviceLink.maxAgeHours, 0...8760)
        c.deviceLink.maxDevices = try ranged("DASH_MAX_DEVICES", c.deviceLink.maxDevices, 1...5)
        c.deviceLink.ttlDays = try ranged("DASH_DEVICE_TTL_DAYS", c.deviceLink.ttlDays, 0...365)
        c.deviceLink.staleDays = try ranged("DASH_DEVICE_STALE_DAYS", c.deviceLink.staleDays, 1...365)
        c.deviceLink.requireTestFlight = (env["DEVICE_LINK_REQUIRE_TESTFLIGHT"] ?? "").lowercased() == "true"
        c.deviceLink.windowMinutes = try ranged("DEVICE_LINK_WINDOW_MINUTES", c.deviceLink.windowMinutes, 1...15)
        return try c.validated()
    }

    /// Cross-field and range checks shared by the environment loader and dashboard overrides (`applying(overrides:)`).
    /// Variables of the per-layer history durations (until 19 Nov 2026). They no longer have any effect: `HISTORY_HOURS` is one duration for all maps.
    public static let legacyHistoryKeys = ["LIGHTNING_HISTORY_HOURS", "CLOUDS_HISTORY_HOURS", "CLOUDMASK_HISTORY_HOURS", "CLOUDMASK_VIS_HISTORY_HOURS",
                                           "CLOUDMASK_VIS_EU_HISTORY_HOURS", "RADAR_EU_HISTORY_HOURS", "RADAR_WORLD_HISTORY_HOURS"]

    /// Operator notices about the environment that never stop the start (logged once at start and shown by `check-config`):
    /// ignored per-layer history variables and an old `HISTORY_HOURS` value that was rounded up to 48 or 72.
    public static func environmentNotices(_ environment: [String: String]) -> [String] {
        let env = environment.filter { !$0.value.isEmpty }
        var out = legacyHistoryKeys.filter { env[$0] != nil }
            .map { "\($0) is ignored: HISTORY_HOURS (48 or 72) sets the history of all maps" }
        if let raw = env["HISTORY_HOURS"], let value = Int(raw), value >= 1, !historyHoursChoices.contains(value),
           let used = historyHoursChoices.first(where: { $0 >= value }) {
            out.append("HISTORY_HOURS=\(value) is no longer valid (only 48 or 72): using \(used)")
        }
        return out
    }

    public func validated() throws -> Config {
        let c = self
        if c.push.enabled {
            guard !c.push.keyPEM.isEmpty, !c.push.keyID.isEmpty, !c.push.teamID.isEmpty, !c.push.topic.isEmpty else {
                throw ConfigError(description: "PUSH_ENABLED=true needs APNS_KEY_FILE, APNS_KEY_ID, APNS_TEAM_ID and APNS_TOPIC")
            }
            guard c.width == PushGrid.width else {
                throw ConfigError(description: "PUSH_ENABLED=true needs IMAGE_WIDTH=\(PushGrid.width) (the push raster is the 1024 px ingest grid)")
            }
        }
        guard (256...2048).contains(c.width) else { throw ConfigError(description: "IMAGE_WIDTH must be between 256 and 2048") }
        guard c.retentionRuns >= 15 else {
            throw ConfigError(description: "RETENTION_RUNS must be at least 15 (12 history analyses, current run, slack)")
        }
        guard Config.historyHoursChoices.contains(c.historyHours) else {
            throw ConfigError(description: "HISTORY_HOURS must be 48 or 72 (one duration for all maps; the DWD radar WMS reaches back about 90 hours)")
        }
        guard (1...168).contains(c.pressureForecastHours) else { throw ConfigError(description: "PRESSURE_FORECAST_HOURS must be between 1 and 168") }
        guard (1...168).contains(c.pressureEUForecastHours) else { throw ConfigError(description: "PRESSURE_EU_FORECAST_HOURS must be between 1 and 168") }
        guard (2...8).contains(c.pressureRetentionRuns) else { throw ConfigError(description: "PRESSURE_RETENTION_RUNS must be between 2 and 8") }
        guard (0...60).contains(c.layerPauseSeconds) else { throw ConfigError(description: "LAYER_PAUSE_SECONDS must be between 0 and 60") }
        guard (1...10).contains(c.dbPoolSize) else { throw ConfigError(description: "DB_POOL_SIZE must be between 1 and 10") }
        guard (1...6).contains(c.workers) else { throw ConfigError(description: "FETCH_WORKERS must be between 1 and 6") }
        return c
    }
}
