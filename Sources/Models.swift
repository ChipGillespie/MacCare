import Foundation

enum SafetyLevel: String, Codable {
    case safe = "Safe to Clean"
    case review = "Review First"
    case caution = "Keep Unless Needed"
}

enum RecommendationCategory: String, Codable, CaseIterable {
    case purgeableAndSnapshots = "Purgeable Space & Time Machine Snapshots"
    case aiClutter = "AI Clutter & Intelligence Caches"
    case cachesAndLogs = "System Junk, App Caches & Logs"
    case developer = "Developer & Xcode Caches"
    case mailAndMessages = "Mail & Messages Attachments"
    case trashBins = "Trash Bins"
    case appStorage = "App Storage & Containers"
    case downloadsAndBackups = "Downloads & Device Backups"
}

struct CleanupRecommendation: Identifiable, Codable, Hashable {
    let id: String
    let title: String
    let subtitle: String
    let explanation: String
    let path: String
    let sizeBytes: Int64
    let category: RecommendationCategory
    let safety: SafetyLevel
    let actionType: ActionType
    var isSelected: Bool

    enum ActionType: String, Codable {
        case thinLocalSnapshots // Thins/deletes local APFS Time Machine snapshots & reclaims purgeable space
        case trashContents      // Moves contents of directory to Trash
        case trashItem          // Moves the item itself to Trash
        case brewCleanup        // Runs brew cleanup --prune=all and trashes cache
        case emptyTrash         // Empties ~/.Trash contents
        case revealOnly         // Opens in Finder for manual inspection
    }

    var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: sizeBytes, countStyle: .file)
    }
}

enum StartupItemKind: String, Codable {
    case loginItem = "macOS Login Item"
    case userAgent = "User LaunchAgent"
    case systemAgent = "System LaunchAgent"
    case systemDaemon = "System LaunchDaemon"
}

struct StartupItem: Identifiable, Codable, Hashable {
    var id: String { "\(kind.rawValue)-\(name)-\(path)" }
    let name: String
    let scope: String
    let kind: StartupItemKind
    let path: String
    let isKnownTrusted: Bool
    let vendor: String
    let modifiedDate: String
    var isRunning: Bool? = nil
    var isKeepAlive: Bool = false

    enum CodingKeys: String, CodingKey {
        case name, scope, kind, path, isKnownTrusted, vendor, modifiedDate, isRunning, isKeepAlive
    }

    init(
        name: String,
        scope: String,
        kind: StartupItemKind,
        path: String,
        isKnownTrusted: Bool,
        vendor: String,
        modifiedDate: String,
        isRunning: Bool? = nil,
        isKeepAlive: Bool = false
    ) {
        self.name = name
        self.scope = scope
        self.kind = kind
        self.path = path
        self.isKnownTrusted = isKnownTrusted
        self.vendor = vendor
        self.modifiedDate = modifiedDate
        self.isRunning = isRunning
        self.isKeepAlive = isKeepAlive
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.name = try c.decode(String.self, forKey: .name)
        self.scope = try c.decode(String.self, forKey: .scope)
        self.kind = try c.decode(StartupItemKind.self, forKey: .kind)
        self.path = try c.decode(String.self, forKey: .path)
        self.isKnownTrusted = try c.decode(Bool.self, forKey: .isKnownTrusted)
        self.vendor = try c.decode(String.self, forKey: .vendor)
        self.modifiedDate = try c.decode(String.self, forKey: .modifiedDate)
        self.isRunning = try c.decodeIfPresent(Bool.self, forKey: .isRunning)
        self.isKeepAlive = try c.decodeIfPresent(Bool.self, forKey: .isKeepAlive) ?? false
    }
}

struct SecurityAudit: Codable {
    var sipEnabled: Bool = false
    var gatekeeperEnabled: Bool = false
    var xprotectVersion: String = "Checking..."
    var xprotectPayloadsVersion: String = "Checking..."
    var xprotectLastUpdated: String = "Unknown"
    var startupItems: [StartupItem] = []
    var touchIDAvailable: Bool = false
    var touchIDEnrolled: Bool = false
    var sudoTouchIDConfigured: Bool = false

    var allSecure: Bool {
        sipEnabled && gatekeeperEnabled && !startupItems.contains(where: { !$0.isKnownTrusted })
    }
}

struct SystemMetrics: Codable {
    var macModel: String = "Mac"
    var osVersion: String = ""
    var uptime: String = ""
    var loadAverage: String = ""
    var touchIDAvailable: Bool = false

    var diskTotalBytes: Int64 = 0
    var diskFreeBytes: Int64 = 0
    var diskPurgeableBytes: Int64 = 0
    var diskAvailableWithPurgeableBytes: Int64 = 0
    var localSnapshotCount: Int = 0
    var diskUsedBytes: Int64 { max(0, diskTotalBytes - diskFreeBytes) }
    var diskUsedExcludingPurgeableBytes: Int64 {
        let effectiveFree = diskAvailableWithPurgeableBytes > 0 ? diskAvailableWithPurgeableBytes : diskFreeBytes
        return max(0, diskTotalBytes - effectiveFree)
    }
    var diskUsedFraction: Double {
        guard diskTotalBytes > 0 else { return 0 }
        return Double(diskUsedBytes) / Double(diskTotalBytes)
    }

    var batteryChargePercent: Int = 0
    var batteryMaxCapacity: String = "N/A"
    var batteryCycleCount: Int = 0
    var batteryCondition: String = "Normal"
    var isCharging: Bool = false
    var hasBattery: Bool = true
    var batteryTemperatureC: Double? = nil
    var batteryDesignCapacityMah: Int = 0
    var batteryRawMaxCapacityMah: Int = 0
    var batteryAmperageMa: Int = 0
    var onACPower: Bool = false

    var memoryTotalGB: Int = 8
    var memoryActiveGB: Double = 0
    var memoryCompressedGB: Double = 0
    var memorySwapUsedGB: Double = 0
    var memorySwapTotalGB: Double = 0
    var memoryPressureLevel: String = "Normal"
    var memorySwapoutsCount: Int64 = 0
    var memorySwapoutsDelta: Int64 = 0

    // Fanless Thermal, Power & Apple Silicon Architecture
    var thermalState: String = "Nominal"
    var lowPowerModeEnabled: Bool = false
    var tcpKeepAliveOnBattery: Bool? = nil
    var powerNapOnBattery: Bool? = nil
    var sleepPreventingAssertions: [String] = []

    // SSD Wear & Low Headroom Guard
    var ssdPercentageUsed: Int? = nil
    var ssdDataUnitsWrittenTB: Double? = nil
    var ssdMediaErrors: Int? = nil
    var isLowSSDHeadroom: Bool {
        diskTotalBytes > 0 && (diskFreeBytes < 20_000_000_000 || diskUsedFraction > 0.88)
    }

    // Apple Silicon Architecture Audit
    var rosettaRunningProcesses: [String] = []
    var intelOnlyAppsCount: Int = 0
    var universalAppsCount: Int = 0

    var topCPUProcesses: [ProcessSummary] = []
    var topMemoryProcesses: [ProcessSummary] = []

    init() {}

    enum CodingKeys: String, CodingKey {
        case macModel, osVersion, uptime, loadAverage, touchIDAvailable
        case diskTotalBytes, diskFreeBytes, diskPurgeableBytes, diskAvailableWithPurgeableBytes, localSnapshotCount
        case batteryChargePercent, batteryMaxCapacity, batteryCycleCount, batteryCondition, isCharging
        case hasBattery, batteryTemperatureC, batteryDesignCapacityMah, batteryRawMaxCapacityMah, batteryAmperageMa, onACPower
        case memoryTotalGB, memoryActiveGB, memoryCompressedGB
        case memorySwapUsedGB, memorySwapTotalGB, memoryPressureLevel, memorySwapoutsCount, memorySwapoutsDelta
        case thermalState, lowPowerModeEnabled, tcpKeepAliveOnBattery, powerNapOnBattery, sleepPreventingAssertions
        case ssdPercentageUsed, ssdDataUnitsWrittenTB, ssdMediaErrors
        case rosettaRunningProcesses, intelOnlyAppsCount, universalAppsCount
        case topCPUProcesses, topMemoryProcesses
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        macModel = try c.decodeIfPresent(String.self, forKey: .macModel) ?? "Mac"
        osVersion = try c.decodeIfPresent(String.self, forKey: .osVersion) ?? ""
        uptime = try c.decodeIfPresent(String.self, forKey: .uptime) ?? ""
        loadAverage = try c.decodeIfPresent(String.self, forKey: .loadAverage) ?? ""
        touchIDAvailable = try c.decodeIfPresent(Bool.self, forKey: .touchIDAvailable) ?? false

        diskTotalBytes = try c.decodeIfPresent(Int64.self, forKey: .diskTotalBytes) ?? 0
        diskFreeBytes = try c.decodeIfPresent(Int64.self, forKey: .diskFreeBytes) ?? 0
        diskPurgeableBytes = try c.decodeIfPresent(Int64.self, forKey: .diskPurgeableBytes) ?? 0
        diskAvailableWithPurgeableBytes = try c.decodeIfPresent(Int64.self, forKey: .diskAvailableWithPurgeableBytes) ?? 0
        localSnapshotCount = try c.decodeIfPresent(Int.self, forKey: .localSnapshotCount) ?? 0

        batteryChargePercent = try c.decodeIfPresent(Int.self, forKey: .batteryChargePercent) ?? 0
        batteryMaxCapacity = try c.decodeIfPresent(String.self, forKey: .batteryMaxCapacity) ?? "N/A"
        batteryCycleCount = try c.decodeIfPresent(Int.self, forKey: .batteryCycleCount) ?? 0
        batteryCondition = try c.decodeIfPresent(String.self, forKey: .batteryCondition) ?? "Normal"
        isCharging = try c.decodeIfPresent(Bool.self, forKey: .isCharging) ?? false
        hasBattery = try c.decodeIfPresent(Bool.self, forKey: .hasBattery) ?? true
        batteryTemperatureC = try c.decodeIfPresent(Double.self, forKey: .batteryTemperatureC)
        batteryDesignCapacityMah = try c.decodeIfPresent(Int.self, forKey: .batteryDesignCapacityMah) ?? 0
        batteryRawMaxCapacityMah = try c.decodeIfPresent(Int.self, forKey: .batteryRawMaxCapacityMah) ?? 0
        batteryAmperageMa = try c.decodeIfPresent(Int.self, forKey: .batteryAmperageMa) ?? 0
        onACPower = try c.decodeIfPresent(Bool.self, forKey: .onACPower) ?? false

        memoryTotalGB = try c.decodeIfPresent(Int.self, forKey: .memoryTotalGB) ?? 8
        memoryActiveGB = try c.decodeIfPresent(Double.self, forKey: .memoryActiveGB) ?? 0
        memoryCompressedGB = try c.decodeIfPresent(Double.self, forKey: .memoryCompressedGB) ?? 0
        memorySwapUsedGB = try c.decodeIfPresent(Double.self, forKey: .memorySwapUsedGB) ?? 0
        memorySwapTotalGB = try c.decodeIfPresent(Double.self, forKey: .memorySwapTotalGB) ?? 0
        memoryPressureLevel = try c.decodeIfPresent(String.self, forKey: .memoryPressureLevel) ?? "Normal"
        memorySwapoutsCount = try c.decodeIfPresent(Int64.self, forKey: .memorySwapoutsCount) ?? 0
        memorySwapoutsDelta = try c.decodeIfPresent(Int64.self, forKey: .memorySwapoutsDelta) ?? 0

        thermalState = try c.decodeIfPresent(String.self, forKey: .thermalState) ?? "Nominal"
        lowPowerModeEnabled = try c.decodeIfPresent(Bool.self, forKey: .lowPowerModeEnabled) ?? false
        tcpKeepAliveOnBattery = try c.decodeIfPresent(Bool.self, forKey: .tcpKeepAliveOnBattery)
        powerNapOnBattery = try c.decodeIfPresent(Bool.self, forKey: .powerNapOnBattery)
        sleepPreventingAssertions = try c.decodeIfPresent([String].self, forKey: .sleepPreventingAssertions) ?? []

        ssdPercentageUsed = try c.decodeIfPresent(Int.self, forKey: .ssdPercentageUsed)
        ssdDataUnitsWrittenTB = try c.decodeIfPresent(Double.self, forKey: .ssdDataUnitsWrittenTB)
        ssdMediaErrors = try c.decodeIfPresent(Int.self, forKey: .ssdMediaErrors)

        rosettaRunningProcesses = try c.decodeIfPresent([String].self, forKey: .rosettaRunningProcesses) ?? []
        intelOnlyAppsCount = try c.decodeIfPresent(Int.self, forKey: .intelOnlyAppsCount) ?? 0
        universalAppsCount = try c.decodeIfPresent(Int.self, forKey: .universalAppsCount) ?? 0

        topCPUProcesses = try c.decodeIfPresent([ProcessSummary].self, forKey: .topCPUProcesses) ?? []
        topMemoryProcesses = try c.decodeIfPresent([ProcessSummary].self, forKey: .topMemoryProcesses) ?? []
    }
}

struct ProcessSummary: Identifiable, Codable, Hashable {
    var id: String { "\(pid)-\(name)-\(cpuPercent)-\(memPercent)-\(rssMB)" }
    let pid: Int32
    let name: String
    let cpuPercent: String
    let memPercent: String
    let rssMB: Double
    let cpuTime: String
    var isGUIApp: Bool = false

    enum CodingKeys: String, CodingKey {
        case pid, name, cpuPercent, memPercent, rssMB, cpuTime, isGUIApp
    }

    init(
        pid: Int32 = 0,
        name: String,
        cpuPercent: String,
        memPercent: String,
        rssMB: Double = 0,
        cpuTime: String = "",
        isGUIApp: Bool = false
    ) {
        self.pid = pid
        self.name = name
        self.cpuPercent = cpuPercent
        self.memPercent = memPercent
        self.rssMB = rssMB
        self.cpuTime = cpuTime
        self.isGUIApp = isGUIApp
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        pid = try c.decodeIfPresent(Int32.self, forKey: .pid) ?? 0
        name = try c.decode(String.self, forKey: .name)
        cpuPercent = try c.decode(String.self, forKey: .cpuPercent)
        memPercent = try c.decode(String.self, forKey: .memPercent)
        rssMB = try c.decodeIfPresent(Double.self, forKey: .rssMB) ?? 0
        cpuTime = try c.decodeIfPresent(String.self, forKey: .cpuTime) ?? ""
        isGUIApp = try c.decodeIfPresent(Bool.self, forKey: .isGUIApp) ?? false
    }
}

struct ScanReport: Codable {
    var timestamp: Date
    var metrics: SystemMetrics
    var recommendations: [CleanupRecommendation]
    var security: SecurityAudit

    var totalCleanableBytes: Int64 {
        recommendations.filter { $0.safety == .safe }.reduce(0) { $0 + $1.sizeBytes }
    }

    var totalReviewableBytes: Int64 {
        recommendations.reduce(0) { $0 + $1.sizeBytes }
    }
}

struct ScheduleConfig: Codable, Equatable {
    enum ScheduleFrequency: String, Codable, CaseIterable {
        case weekly = "Weekly"
        case daily = "Daily"
    }

    var isEnabled: Bool = false
    var frequency: ScheduleFrequency = .weekly
    var weekday: Int = 1 // 1 = Sunday, 2 = Monday, ..., 7 = Saturday
    var hour: Int = 10
    var minute: Int = 0

    enum CodingKeys: String, CodingKey {
        case isEnabled, frequency, weekday, hour, minute
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        isEnabled = try c.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? false
        frequency = try c.decodeIfPresent(ScheduleFrequency.self, forKey: .frequency) ?? .weekly
        weekday = try c.decodeIfPresent(Int.self, forKey: .weekday) ?? 1
        hour = try c.decodeIfPresent(Int.self, forKey: .hour) ?? 10
        minute = try c.decodeIfPresent(Int.self, forKey: .minute) ?? 0
    }

    static let weekdays: [(Int, String)] = [
        (1, "Sunday"),
        (2, "Monday"),
        (3, "Tuesday"),
        (4, "Wednesday"),
        (5, "Thursday"),
        (6, "Friday"),
        (7, "Saturday")
    ]
}

// MARK: - App Uninstaller Models

enum AssociatedFileKind: String, Codable, CaseIterable {
    case appBundle = "Application Bundle"
    case loginItem = "macOS Login Item"
    case launchDaemonOrAgent = "Background Agent / Daemon"
    case privilegedHelper = "Privileged Helper Tool"
    case applicationSupport = "Application Support"
    case container = "Sandbox / Group Container"
    case cache = "Caches"
    case preferences = "Preferences (.plist)"
    case savedStateAndLogs = "Saved State, Logs & HTTP Storage"
    case receipt = "Installer Receipt"
}

struct AssociatedAppFile: Identifiable, Hashable {
    var id: String { path }
    let path: String
    let kind: AssociatedFileKind
    let sizeBytes: Int64
    let requiresAdmin: Bool
    var isSelected: Bool
    var loginItemName: String? = nil

    var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: sizeBytes, countStyle: .file)
    }
}

struct InstalledAppInfo: Identifiable, Hashable {
    var id: String { appPath }
    let name: String
    let bundleId: String
    let version: String
    let appPath: String
    let appSizeBytes: Int64

    var formattedAppSize: String {
        ByteCountFormatter.string(fromByteCount: appSizeBytes, countStyle: .file)
    }
}

// MARK: - Large & Duplicate Files Models

struct LargeFileItem: Identifiable, Hashable {
    var id: String { path }
    let name: String
    let path: String
    let sizeBytes: Int64
    let modifiedDate: Date
    var isSelected: Bool

    var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: sizeBytes, countStyle: .file)
    }
}

struct DuplicateFileGroup: Identifiable, Hashable {
    let id: String // SHA256 hash
    let fileSizeBytes: Int64
    var files: [LargeFileItem]

    var wastedBytes: Int64 {
        guard files.count > 1 else { return 0 }
        return fileSizeBytes * Int64(files.count - 1)
    }

    var formattedEachSize: String {
        ByteCountFormatter.string(fromByteCount: fileSizeBytes, countStyle: .file)
    }

    var formattedWastedSize: String {
        ByteCountFormatter.string(fromByteCount: wastedBytes, countStyle: .file)
    }
}

// MARK: - App Updater Models

enum UpdateSourceKind: String, Codable {
    case homebrewCask = "Homebrew GUI App (Cask)"
    case homebrewFormula = "Homebrew CLI Package"
    case sparkleFeed = "Direct App (Sparkle Feed)"
}

struct UpdatableAppItem: Identifiable, Hashable {
    var id: String { "\(source.rawValue)-\(identifier)" }
    let name: String
    let identifier: String
    let currentVersion: String
    let latestVersion: String
    let source: UpdateSourceKind
    let appPath: String?
    var isSelected: Bool
}

// MARK: - Malware Scanner Models (Apple XProtect + YARA)

enum MalwareScanMode: String, CaseIterable, Identifiable {
    case quick = "Quick Threat Scan (Downloads, Desktop & Startup)"
    case deep = "Deep System Scan (All User Folders + /Applications)"
    case custom = "Scan Custom File or Folder..."

    var id: String { rawValue }
}

enum ThreatSeverity: String, Codable {
    case critical = "Malware Signature Match"
    case suspicious = "Unsigned / Tampered Binary"
    case warning = "Suspicious Script / Persistence"
}

struct MalwareThreatFinding: Identifiable, Hashable {
    var id: String { "\(ruleName)-\(filePath)" }
    let ruleName: String
    let engine: String // "Apple XProtect YARA", "Community macOS YARA", "Apple Gatekeeper / Codesign"
    let severity: ThreatSeverity
    let filePath: String
    let description: String
    var isSelected: Bool
}

struct MalwareDefinitionStatus {
    var yaraInstalled: Bool = false
    var yaraVersion: String = "Not Installed"
    var xprotectYaraVersion: String = "Unknown"
    var xprotectYaraRuleCount: Int = 0
    var xprotectLastUpdated: String = "Unknown"
    var communityRulesCount: Int = 0
    var communityRulesLastUpdated: String = "Not Downloaded Yet"
}

