import Foundation
import AppKit
import IOKit
import CryptoKit
import MachO

struct RunningAppArchSnapshot: Sendable {
    let pid: Int32
    let name: String
    let isRosetta: Bool
    let isRegularGUIApp: Bool
}

@MainActor
final class SystemScanner: ObservableObject {
    @Published var report: ScanReport?
    @Published var isScanning: Bool = false
    @Published var isScanningHeavyStorage: Bool = false
    @Published var hasScannedHeavyStorage: Bool = false
    @Published var scanProgressText: String = "Ready"
    @Published var statusBannerMessage: String?
    @Published var schedule: ScheduleConfig = ScheduleConfig()

    private let homeDir = FileManager.default.homeDirectoryForCurrentUser.path
    private var appSupportDir: String {
        "\(homeDir)/Library/Application Support/MacCare"
    }
    private var lastReportPath: String {
        "\(appSupportDir)/last_report.json"
    }
    private var scheduleConfigPath: String {
        "\(appSupportDir)/schedule.json"
    }
    var launchAgentPath: String {
        "\(homeDir)/Library/LaunchAgents/com.chip.maccare.weekly.plist"
    }

    init() {
        loadSavedState()
    }

    func loadSavedState() {
        let fm = FileManager.default
        if let data = fm.contents(atPath: lastReportPath),
           let decoded = try? JSONDecoder().decode(ScanReport.self, from: data) {
            self.report = decoded
        }
        if let data = fm.contents(atPath: scheduleConfigPath),
           let decoded = try? JSONDecoder().decode(ScheduleConfig.self, from: data) {
            self.schedule = decoded
        } else {
            self.schedule.isEnabled = fm.fileExists(atPath: launchAgentPath)
        }
    }

    func saveReport(_ report: ScanReport) {
        let fm = FileManager.default
        try? fm.createDirectory(atPath: appSupportDir, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(report) {
            try? data.write(to: URL(fileURLWithPath: lastReportPath), options: .atomic)
        }
    }

    func runFullScan() async {
        guard !isScanning else { return }
        isScanning = true
        statusBannerMessage = nil
        scanProgressText = "Checking hardware, battery, thermal state, AI clutter, caches, and startup items..."

        let home = homeDir
        let prevSwapouts = report?.metrics.memorySwapoutsCount
        let runningApps = Self.captureRunningAppSnapshots()
        let newReport = await Task.detached(priority: .userInitiated) { () -> ScanReport in
            let metrics = Self.collectSystemMetrics(previousSwapouts: prevSwapouts, runningAppSnapshots: runningApps)
            let recommendations = Self.collectRecommendations(homeDir: home)
            let security = Self.collectSecurityAudit(homeDir: home)
            return ScanReport(
                timestamp: Date(),
                metrics: metrics,
                recommendations: recommendations,
                security: security
            )
        }.value

        self.report = newReport
        self.hasScannedHeavyStorage = false
        saveReport(newReport)
        isScanning = false
        scanProgressText = "Last scan completed at \( newReport.timestamp.formatted(date: .abbreviated, time: .shortened) )"
    }

    /// Opt-in on-demand scan of ~/Library/Application Support, non-Apple Containers, and iCloud Mobile Documents.
    /// Kept off launch to avoid slow disk I/O and macOS TCC prompts on Apple app containers.
    func scanHeavyAppContainersAndSupport() async {
        guard !isScanning, !isScanningHeavyStorage else { return }
        guard var current = report else { return }
        isScanningHeavyStorage = true
        statusBannerMessage = nil

        let home = homeDir
        let existingPaths = Set(
            current.recommendations
                .filter { $0.id != "icloud-drive-cache" && !$0.id.hasPrefix("dyn-appstore-") }
                .map { URL(fileURLWithPath: $0.path).standardized.path }
        )

        let discovered = await Task.detached(priority: .userInitiated) {
            Self.collectHeavyStorageRecommendations(homeDir: home, excludingPaths: existingPaths)
        }.value

        current.recommendations.removeAll { $0.id == "icloud-drive-cache" || $0.id.hasPrefix("dyn-appstore-") }
        current.recommendations.append(contentsOf: discovered)
        current.recommendations.sort { $0.sizeBytes > $1.sizeBytes }
        self.report = current
        self.hasScannedHeavyStorage = true
        saveReport(current)
        isScanningHeavyStorage = false

        if discovered.isEmpty {
            statusBannerMessage = "Scanned Application Support, non-Apple Containers, and Mobile Documents — no items >= 250 MB found."
        } else {
            statusBannerMessage = "Found \(discovered.count) large app container / support store(s) (>= 250 MB)."
        }
    }

    /// Refreshes lightweight live telemetry (memory, swap, thermal, battery, storage) without re-running full disk scans.
    func refreshQuickMetrics() async {
        guard !isScanning else { return }
        let prevSwapouts = report?.metrics.memorySwapoutsCount
        let runningApps = Self.captureRunningAppSnapshots()
        let freshMetrics = await Task.detached(priority: .userInitiated) {
            Self.collectSystemMetrics(previousSwapouts: prevSwapouts, runningAppSnapshots: runningApps)
        }.value

        if var current = report {
            current.metrics = freshMetrics
            current.timestamp = Date()
            self.report = current
            saveReport(current)
        } else {
            await runFullScan()
        }
    }

    /// Safely asks a regular user GUI application (never system daemons) to quit to relieve 8 GB RAM / swap pressure.
    func terminateRunningApp(pid: Int32) -> Bool {
        guard pid > 0, let running = NSRunningApplication(processIdentifier: pid) else { return false }
        guard running.activationPolicy == .regular else { return false }
        let ok = running.terminate()
        if ok {
            let appName = running.localizedName ?? "App"
            statusBannerMessage = "Requested '\(appName)' (PID \(pid)) to quit to free Unified Memory."
            Task {
                try? await Task.sleep(nanoseconds: 900_000_000)
                await refreshQuickMetrics()
            }
        }
        return ok
    }

    // MARK: - Background CLI Mode (Scheduled Health Check)

    static func runBackgroundScanAndNotify() async {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let appSupport = "\(home)/Library/Application Support/MacCare"
        let reportFile = "\(appSupport)/last_report.json"

        var previousSwapouts: Int64? = nil
        if let existingData = FileManager.default.contents(atPath: reportFile),
           let existingReport = try? JSONDecoder().decode(ScanReport.self, from: existingData) {
            previousSwapouts = existingReport.metrics.memorySwapoutsCount
        }

        sendNotification(
            title: "MacCare Health Check Started",
            body: "Scanning your Mac's storage, memory/swap, thermals, caches, battery, and security..."
        )

        let metrics = collectSystemMetrics(previousSwapouts: previousSwapouts)
        let recommendations = collectRecommendations(homeDir: home)
        let security = collectSecurityAudit(homeDir: home)
        let report = ScanReport(
            timestamp: Date(),
            metrics: metrics,
            recommendations: recommendations,
            security: security
        )

        try? FileManager.default.createDirectory(atPath: appSupport, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(report) {
            try? data.write(to: URL(fileURLWithPath: reportFile), options: .atomic)
        }

        let cleanableStr = ByteCountFormatter.string(fromByteCount: report.totalCleanableBytes, countStyle: .file)
        let freeStr = ByteCountFormatter.string(fromByteCount: metrics.diskFreeBytes, countStyle: .file)
        let alerts = evaluateHealthAlerts(metrics: metrics, security: security)

        if alerts.isEmpty {
            sendNotification(
                title: "MacCare Health Check Complete",
                body: "Free: \(freeStr) • Safe to clean: \(cleanableStr) • All Air health checks nominal."
            )
        } else {
            let alertText = alerts.prefix(2).joined(separator: "; ")
            sendNotification(
                title: "MacCare Health Alert (\(alerts.count) notice\(alerts.count == 1 ? "" : "s"))",
                body: "\(alertText). Free: \(freeStr) • Cleanable: \(cleanableStr)."
            )
        }
        try? await Task.sleep(nanoseconds: 1_500_000_000)
    }

    nonisolated static func sendNotification(title: String, body: String) {
        let escapedTitle = title
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let escapedBody = body
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let script = "display notification \"\(escapedBody)\" with title \"\(escapedTitle)\" sound name \"Glass\""
        _ = runShell("/usr/bin/osascript", args: ["-e", script])
    }

    // MARK: - Actions on Recommendations

    func toggleSelection(for id: String) {
        guard var current = report,
              let idx = current.recommendations.firstIndex(where: { $0.id == id }) else { return }
        current.recommendations[idx].isSelected.toggle()
        report = current
    }

    func revealInFinder(_ path: String) {
        let url = URL(fileURLWithPath: path)
        if FileManager.default.fileExists(atPath: path) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            let parent = url.deletingLastPathComponent()
            NSWorkspace.shared.open(parent)
        }
    }

    func performAction(for item: CleanupRecommendation, keepMostRecentSnapshot: Bool = false) async {
        await performActions(for: [item], keepMostRecentSnapshot: keepMostRecentSnapshot)
    }

    func performSelectedActions(keepMostRecentSnapshot: Bool = true) async {
        guard let current = report else { return }
        let selected = current.recommendations.filter { $0.isSelected && $0.actionType != .revealOnly }
        guard !selected.isEmpty else { return }
        await performActions(for: selected, keepMostRecentSnapshot: keepMostRecentSnapshot)
    }

    private func performActions(for items: [CleanupRecommendation], keepMostRecentSnapshot: Bool = false) async {
        isScanning = true
        var freedBytes: Int64 = 0
        var cleanedNames: [String] = []

        for item in items {
            scanProgressText = "Cleaning \(item.title)..."
            let success = await Task.detached(priority: .userInitiated) { () -> Bool in
                let fm = FileManager.default
                switch item.actionType {
                case .thinLocalSnapshots:
                    _ = Self.runShell("/usr/bin/qlmanage", args: ["-r", "cache"])
                    let allDates = Self.localSnapshotDates().sorted()
                    guard !allDates.isEmpty else { return false }

                    if keepMostRecentSnapshot {
                        let olderDates = Array(allDates.dropLast())
                        guard !olderDates.isEmpty else { return false }
                        for date in olderDates {
                            _ = Self.runShell("/usr/bin/tmutil", args: ["deletelocalsnapshots", date])
                        }
                        let currentDates = Set(Self.localSnapshotDates())
                        let remainingOlder = olderDates.filter { currentDates.contains($0) }
                        if !remainingOlder.isEmpty {
                            let cmds = remainingOlder.map { "/usr/bin/tmutil deletelocalsnapshots \"\($0)\"" }.joined(separator: " ; ")
                            let result = await TouchIDManager.shared.runPrivilegedCommand(
                                cmds,
                                reason: "Authenticate with Touch ID to delete older APFS snapshots"
                            )
                            if !result.success {
                                return false
                            }
                        }
                    } else {
                        _ = Self.runShell("/usr/bin/tmutil", args: ["thinlocalsnapshots", "/", "100000000000", "4"])
                        for date in allDates {
                            _ = Self.runShell("/usr/bin/tmutil", args: ["deletelocalsnapshots", date])
                        }
                        let datesRemaining = Self.localSnapshotDates()
                        if !datesRemaining.isEmpty {
                            let cmd = "/usr/bin/tmutil thinlocalsnapshots / 100000000000 4 ; for d in $(/usr/bin/tmutil listlocalsnapshotdates / | /usr/bin/grep -E '^[0-9]{4}-'); do /usr/bin/tmutil deletelocalsnapshots \"$d\"; done"
                            let result = await TouchIDManager.shared.runPrivilegedCommand(
                                cmd,
                                reason: "Authenticate with Touch ID to delete all APFS snapshots"
                            )
                            if !result.success {
                                return false
                            }
                        }
                    }
                    // Allow APFS kernel background thread time to reclaim snapshot blocks and update purgeable counters
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                    return true
                case .trashItem:
                    guard fm.fileExists(atPath: item.path) else { return false }
                    do {
                        try fm.trashItem(at: URL(fileURLWithPath: item.path), resultingItemURL: nil)
                        return true
                    } catch {
                        return false
                    }
                case .trashContents:
                    guard let children = try? fm.contentsOfDirectory(atPath: item.path) else { return false }
                    var movedAny = false
                    for child in children {
                        let full = "\(item.path)/\(child)"
                        if (try? fm.trashItem(at: URL(fileURLWithPath: full), resultingItemURL: nil)) != nil {
                            movedAny = true
                        }
                    }
                    return movedAny
                case .brewCleanup:
                    if fm.fileExists(atPath: "/opt/homebrew/bin/brew") {
                        _ = Self.runShell("/opt/homebrew/bin/brew", args: ["cleanup", "--prune=all"])
                    }
                    if fm.fileExists(atPath: item.path),
                       let children = try? fm.contentsOfDirectory(atPath: item.path) {
                        for child in children {
                            let full = "\(item.path)/\(child)"
                            _ = try? fm.trashItem(at: URL(fileURLWithPath: full), resultingItemURL: nil)
                        }
                    }
                    return true
                case .emptyTrash:
                    guard let children = try? fm.contentsOfDirectory(atPath: item.path) else { return false }
                    var removedAny = false
                    for child in children {
                        let full = "\(item.path)/\(child)"
                        if (try? fm.removeItem(atPath: full)) != nil {
                            removedAny = true
                        }
                    }
                    return removedAny
                case .revealOnly:
                    return false
                }
            }.value

            if success {
                freedBytes += item.sizeBytes
                cleanedNames.append(item.title)
            }
        }

        isScanning = false
        await runFullScan()

        if !cleanedNames.isEmpty {
            let formatted = ByteCountFormatter.string(fromByteCount: freedBytes, countStyle: .file)
            statusBannerMessage = "Processed \(cleanedNames.joined(separator: ", ")) (\(formatted)). (Items moved to Trash can be restored anytime before emptying Trash.)"
        } else {
            statusBannerMessage = "No items were moved. Check permissions or inspect in Finder."
        }
    }

    // MARK: - Startup & Login Item Removal

    func removeStartupItem(_ item: StartupItem) async {
        let home = homeDir
        let msg = await Task.detached(priority: .userInitiated) { () -> String in
            let fm = FileManager.default
            let uid = getuid()

            switch item.kind {
            case .loginItem:
                let escapedName = item.name
                    .replacingOccurrences(of: "\\", with: "\\\\")
                    .replacingOccurrences(of: "\"", with: "\\\"")
                let script = "tell application \"System Events\" to delete login item \"\(escapedName)\""
                _ = Self.runShell("/usr/bin/osascript", args: ["-e", script])
                return "Removed Login Item '\(item.name)' from macOS Login Items."
            case .userAgent:
                _ = Self.runShell("/bin/launchctl", args: ["bootout", "gui/\(uid)", item.path])
                _ = Self.runShell("/bin/launchctl", args: ["unload", item.path])
                if fm.fileExists(atPath: item.path) {
                    _ = try? fm.trashItem(at: URL(fileURLWithPath: item.path), resultingItemURL: nil)
                }
                return "Unloaded and moved User LaunchAgent '\(item.name)' to your Trash."
            case .systemAgent, .systemDaemon:
                let escapedPath = item.path.replacingOccurrences(of: "'", with: "'\\''")
                let shortHash = SHA256.hash(data: Data(item.path.utf8)).prefix(3).map { String(format: "%02x", $0) }.joined()
                let trashDest = "\(home)/.Trash/\(item.name)-\(Int(Date().timeIntervalSince1970))-\(shortHash)".replacingOccurrences(of: "'", with: "'\\''")
                let cmd = "/bin/launchctl bootout system '\(escapedPath)' 2>/dev/null || /bin/launchctl unload '\(escapedPath)' 2>/dev/null || true ; /bin/mv -n '\(escapedPath)' '\(trashDest)' && /usr/sbin/chown \(uid):staff '\(trashDest)'"
                let result = await TouchIDManager.shared.runPrivilegedCommand(
                    cmd,
                    reason: "Authenticate with Touch ID to unload and move '\(item.name)' to Trash"
                )
                if !result.success {
                    if result.canceled {
                        return "Canceled removing '\(item.name)'."
                    }
                    return "Could not remove '\(item.name)': \(result.output)"
                }
                return "Unloaded and moved System Startup Item '\(item.name)' to your Trash."
            }
        }.value

        await runFullScan()
        statusBannerMessage = msg
    }

    // MARK: - Background Schedule (LaunchAgent)

    func updateSchedule(_ newSchedule: ScheduleConfig) {
        self.schedule = newSchedule
        let fm = FileManager.default
        try? fm.createDirectory(atPath: appSupportDir, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(newSchedule) {
            try? data.write(to: URL(fileURLWithPath: scheduleConfigPath), options: .atomic)
        }

        let uid = getuid()
        if newSchedule.isEnabled {
            let executablePath = Bundle.main.executablePath ?? "/Applications/MacCare.app/Contents/MacOS/MacCare"
            var calendarInterval: [String: Int] = [
                "Hour": newSchedule.hour,
                "Minute": newSchedule.minute
            ]
            if newSchedule.frequency == .weekly {
                calendarInterval["Weekday"] = newSchedule.weekday
            }

            let plist: [String: Any] = [
                "Label": "com.chip.maccare.weekly",
                "ProgramArguments": [executablePath, "--background-scan"],
                "StartCalendarInterval": calendarInterval,
                "StandardOutPath": "\(appSupportDir)/weekly_scan.log",
                "StandardErrorPath": "\(appSupportDir)/weekly_scan.log",
                "RunAtLoad": false
            ]
            let launchAgentsDir = "\(homeDir)/Library/LaunchAgents"
            try? fm.createDirectory(atPath: launchAgentsDir, withIntermediateDirectories: true)
            if let plistData = try? PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0) {
                try? plistData.write(to: URL(fileURLWithPath: launchAgentPath), options: .atomic)
            }
            _ = Self.runShell("/bin/launchctl", args: ["bootout", "gui/\(uid)", launchAgentPath])
            _ = Self.runShell("/bin/launchctl", args: ["bootstrap", "gui/\(uid)", launchAgentPath])
            if newSchedule.frequency == .daily {
                statusBannerMessage = String(format: "Daily background scan scheduled at %02d:%02d.", newSchedule.hour, newSchedule.minute)
            } else {
                let dayName = ScheduleConfig.weekdays.first(where: { $0.0 == newSchedule.weekday })?.1 ?? "Sunday"
                statusBannerMessage = String(format: "Weekly background scan scheduled for %@s at %02d:%02d.", dayName, newSchedule.hour, newSchedule.minute)
            }
        } else {
            _ = Self.runShell("/bin/launchctl", args: ["bootout", "gui/\(uid)", launchAgentPath])
            try? fm.removeItem(atPath: launchAgentPath)
            statusBannerMessage = "Background health schedule turned off."
        }
    }

    func testNotificationNow() {
        Task {
            await Self.runBackgroundScanAndNotify()
            loadSavedState()
            statusBannerMessage = "Sent start & completion notifications and refreshed the report!"
        }
    }

    // MARK: - Collectors

    nonisolated static var appVersion: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "2.6.1"
    }

    nonisolated static var appBuildNumber: String {
        (Bundle.main.infoDictionary?["CFBundleVersion"] as? String) ?? "27"
    }

    nonisolated static func detectHardwareModel() -> String {
        let hwOut = runShell("/usr/sbin/system_profiler", args: ["SPHardwareDataType"])
        var modelName = ""
        var chipName = ""
        for line in hwOut.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("Model Name:") {
                modelName = trimmed.replacingOccurrences(of: "Model Name:", with: "").trimmingCharacters(in: .whitespaces)
            } else if trimmed.hasPrefix("Chip:") {
                chipName = trimmed.replacingOccurrences(of: "Chip:", with: "").trimmingCharacters(in: .whitespaces)
            } else if trimmed.hasPrefix("Processor Name:") && chipName.isEmpty {
                chipName = trimmed.replacingOccurrences(of: "Processor Name:", with: "").trimmingCharacters(in: .whitespaces)
            }
        }
        if chipName.isEmpty {
            chipName = runShell("/usr/sbin/sysctl", args: ["-n", "machdep.cpu.brand_string"]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if modelName.isEmpty {
            modelName = runShell("/usr/sbin/sysctl", args: ["-n", "hw.model"]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if !chipName.isEmpty && !modelName.isEmpty {
            return "\(chipName) \(modelName)"
        } else if !modelName.isEmpty {
            return modelName
        } else if !chipName.isEmpty {
            return "\(chipName) Mac"
        }
        return "Mac"
    }

    nonisolated static func parseSwapUsage(_ raw: String) -> (usedGB: Double, totalGB: Double) {
        func extractGB(label: String) -> Double {
            guard let range = raw.range(of: "\(label) = ") else { return 0 }
            let after = raw[range.upperBound...]
            let token = after.split(separator: " ", maxSplits: 1).first.map(String.init) ?? ""
            guard !token.isEmpty else { return 0 }
            let upper = token.uppercased()
            if upper.hasSuffix("G"), let val = Double(upper.dropLast()) {
                return val
            } else if upper.hasSuffix("M"), let val = Double(upper.dropLast()) {
                return val / 1024.0
            } else if upper.hasSuffix("K"), let val = Double(upper.dropLast()) {
                return val / (1024.0 * 1024.0)
            } else if let val = Double(upper) {
                return val / 1024.0
            }
            return 0
        }
        return (extractGB(label: "used"), extractGB(label: "total"))
    }

    nonisolated static func parseBatteryTemperatureC(rawValue: Int) -> Double? {
        if rawValue > 10000 {
            let celsius = (Double(rawValue) / 100.0) - 273.15
            return (0.0...95.0).contains(celsius) ? celsius : nil
        } else if (1000...9500).contains(rawValue) {
            return Double(rawValue) / 100.0
        }
        return nil
    }

    nonisolated static func evaluateHealthAlerts(metrics: SystemMetrics, security: SecurityAudit) -> [String] {
        var alerts: [String] = []
        if metrics.isLowSSDHeadroom {
            let freeStr = ByteCountFormatter.string(fromByteCount: metrics.diskFreeBytes, countStyle: .file)
            alerts.append("Low SSD Free Space (\(freeStr))")
        }
        if metrics.memorySwapUsedGB >= 2.0 || metrics.memoryPressureLevel != "Normal" {
            alerts.append(String(format: "High Memory/Swap Pressure (%.1f GB Swap, %@)", metrics.memorySwapUsedGB, metrics.memoryPressureLevel))
        }
        if metrics.thermalState == "Serious" || metrics.thermalState == "Critical" {
            alerts.append("Thermal Throttling Risk (\(metrics.thermalState))")
        }
        if metrics.hasBattery && metrics.batteryCondition.lowercased() != "normal" && !metrics.batteryCondition.isEmpty {
            alerts.append("Battery Service Recommended (\(metrics.batteryCondition))")
        }
        if !security.allSecure {
            alerts.append("Review Security / Startup Items")
        }
        return alerts
    }

    nonisolated private static func readBatteryTelemetryFromIOKit(into m: inout SystemMetrics) -> Bool {
        guard let matching = IOServiceMatching("AppleSmartBattery") else { return false }
        let service = IOServiceGetMatchingService(kIOMainPortDefault, matching)
        guard service != 0 else { return false }
        defer { IOObjectRelease(service) }

        var propsRef: Unmanaged<CFMutableDictionary>?
        guard IORegistryEntryCreateCFProperties(service, &propsRef, kCFAllocatorDefault, 0) == KERN_SUCCESS,
              let props = propsRef?.takeRetainedValue() as? [String: Any] else {
            return false
        }

        m.hasBattery = true
        if let tempRaw = props["Temperature"] as? Int,
           let tempC = parseBatteryTemperatureC(rawValue: tempRaw) {
            m.batteryTemperatureC = tempC
        }
        if let design = props["DesignCapacity"] as? Int, design > 0 {
            m.batteryDesignCapacityMah = design
        }
        if let rawMax = (props["AppleRawMaxCapacity"] as? Int) ?? (props["NominalChargeCapacity"] as? Int), rawMax > 0 {
            m.batteryRawMaxCapacityMah = rawMax
        }
        if let amp = props["Amperage"] as? Int {
            m.batteryAmperageMa = amp
        }
        if let ext = props["ExternalConnected"] as? Bool {
            m.onACPower = ext
        }
        if let chg = props["IsCharging"] as? Bool {
            m.isCharging = chg
        }
        if m.batteryChargePercent == 0, let pct = props["CurrentCapacity"] as? Int {
            m.batteryChargePercent = pct
        }
        if m.batteryCycleCount == 0, let cycles = props["CycleCount"] as? Int {
            m.batteryCycleCount = cycles
        }
        return true
    }

    @MainActor
    static func captureRunningAppSnapshots() -> [RunningAppArchSnapshot] {
        NSWorkspace.shared.runningApplications.map { app in
            let name = app.localizedName ?? app.bundleURL?.deletingPathExtension().lastPathComponent ?? "Intel Process"
            return RunningAppArchSnapshot(
                pid: app.processIdentifier,
                name: name,
                isRosetta: app.executableArchitecture == NSBundleExecutableArchitectureX86_64,
                isRegularGUIApp: app.activationPolicy == .regular
            )
        }
    }

    nonisolated static func collectSystemMetrics(
        previousSwapouts: Int64? = nil,
        runningAppSnapshots: [RunningAppArchSnapshot]? = nil
    ) -> SystemMetrics {
        var m = SystemMetrics()

        m.macModel = detectHardwareModel()
        m.touchIDAvailable = TouchIDManager.checkHardwareAvailable()

        let swVers = runShell("/usr/bin/sw_vers", args: ["-productVersion"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let buildVers = runShell("/usr/bin/sw_vers", args: ["-buildVersion"]).trimmingCharacters(in: .whitespacesAndNewlines)
        m.osVersion = "macOS \(swVers) (\(buildVers))"

        let uptimeRaw = runShell("/usr/bin/uptime", args: []).trimmingCharacters(in: .whitespacesAndNewlines)
        if let loadRange = uptimeRaw.range(of: "load averages:") {
            m.loadAverage = String(uptimeRaw[loadRange.upperBound...]).trimmingCharacters(in: .whitespaces)
        }
        if let upRange = uptimeRaw.range(of: "up "),
           let usersRange = uptimeRaw.range(of: " user") {
            let sub = uptimeRaw[upRange.upperBound..<usersRange.lowerBound]
            if let lastComma = sub.lastIndex(of: ",") {
                m.uptime = String(sub[..<lastComma]).trimmingCharacters(in: .whitespaces)
            }
        }

        if let attrs = try? FileManager.default.attributesOfFileSystem(forPath: "/System/Volumes/Data") {
            m.diskTotalBytes = (attrs[.systemSize] as? NSNumber)?.int64Value ?? 0
            m.diskFreeBytes = (attrs[.systemFreeSize] as? NSNumber)?.int64Value ?? 0
        }

        let rootURL = URL(fileURLWithPath: "/")
        if let vals = try? rootURL.resourceValues(forKeys: [
            .volumeTotalCapacityKey,
            .volumeAvailableCapacityKey,
            .volumeAvailableCapacityForImportantUsageKey
        ]) {
            let strictFree = Int64(vals.volumeAvailableCapacity ?? Int(m.diskFreeBytes))
            let importantFree = vals.volumeAvailableCapacityForImportantUsage ?? strictFree
            m.diskAvailableWithPurgeableBytes = max(strictFree, importantFree)
            m.diskPurgeableBytes = max(0, importantFree - strictFree)
        }
        m.localSnapshotCount = localSnapshotDates().count

        // Battery (IOKit + SPPowerDataType)
        let foundIOKitBattery = readBatteryTelemetryFromIOKit(into: &m)
        let powerOut = runShell("/usr/sbin/system_profiler", args: ["SPPowerDataType"])
        var sawSPPowerBattery = false
        for line in powerOut.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("State of Charge (%):") {
                sawSPPowerBattery = true
                m.batteryChargePercent = Int(trimmed.replacingOccurrences(of: "State of Charge (%):", with: "").trimmingCharacters(in: .whitespaces)) ?? 0
            } else if trimmed.hasPrefix("Maximum Capacity:") {
                sawSPPowerBattery = true
                m.batteryMaxCapacity = trimmed.replacingOccurrences(of: "Maximum Capacity:", with: "").trimmingCharacters(in: .whitespaces)
            } else if trimmed.hasPrefix("Cycle Count:") {
                sawSPPowerBattery = true
                m.batteryCycleCount = Int(trimmed.replacingOccurrences(of: "Cycle Count:", with: "").trimmingCharacters(in: .whitespaces)) ?? 0
            } else if trimmed.hasPrefix("Condition:") {
                sawSPPowerBattery = true
                m.batteryCondition = trimmed.replacingOccurrences(of: "Condition:", with: "").trimmingCharacters(in: .whitespaces)
            } else if trimmed.hasPrefix("Charging:") && m.isCharging == false {
                let val = trimmed.replacingOccurrences(of: "Charging:", with: "").trimmingCharacters(in: .whitespaces)
                if val.lowercased() == "yes" { m.isCharging = true }
            } else if trimmed.hasPrefix("Connected:") && m.onACPower == false {
                let val = trimmed.replacingOccurrences(of: "Connected:", with: "").trimmingCharacters(in: .whitespaces)
                if val.lowercased() == "yes" { m.onACPower = true }
            }
        }
        m.hasBattery = foundIOKitBattery || sawSPPowerBattery
        if !m.hasBattery {
            m.batteryCondition = "No Battery (Desktop Mac)"
        }

        // Memory, Swap & Pressure
        let memBytesStr = runShell("/usr/sbin/sysctl", args: ["-n", "hw.memsize"]).trimmingCharacters(in: .whitespacesAndNewlines)
        if let memBytes = Int64(memBytesStr) {
            m.memoryTotalGB = Int(memBytes / (1024 * 1024 * 1024))
        }
        let pageSizeStr = runShell("/usr/sbin/sysctl", args: ["-n", "vm.pagesize"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let pageSizeBytes = Double(pageSizeStr) ?? 16384.0
        let pageSizeGB = pageSizeBytes / (1024.0 * 1024.0 * 1024.0)

        let vmOut = runShell("/usr/bin/vm_stat", args: [])
        var activePages: Double = 0
        var wiredPages: Double = 0
        var compressedPages: Double = 0
        var swapoutsCount: Int64 = 0
        for line in vmOut.components(separatedBy: .newlines) {
            if line.contains("Pages active:") {
                activePages = parseVmStatNumber(line)
            } else if line.contains("Pages wired down:") {
                wiredPages = parseVmStatNumber(line)
            } else if line.contains("Pages occupied by compressor:") {
                compressedPages = parseVmStatNumber(line)
            } else if line.contains("Swapouts:") {
                swapoutsCount = Int64(parseVmStatNumber(line))
            }
        }
        m.memoryActiveGB = (activePages + wiredPages) * pageSizeGB
        m.memoryCompressedGB = compressedPages * pageSizeGB
        m.memorySwapoutsCount = swapoutsCount
        if let prev = previousSwapouts, prev > 0, swapoutsCount >= prev {
            m.memorySwapoutsDelta = swapoutsCount - prev
        }

        let swapRaw = runShell("/usr/sbin/sysctl", args: ["-n", "vm.swapusage"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let parsedSwap = parseSwapUsage(swapRaw)
        m.memorySwapUsedGB = parsedSwap.usedGB
        m.memorySwapTotalGB = parsedSwap.totalGB

        let pressureStr = runShell("/usr/sbin/sysctl", args: ["-n", "kern.memorystatus_vm_pressure_level"]).trimmingCharacters(in: .whitespacesAndNewlines)
        switch Int(pressureStr) {
        case 4: m.memoryPressureLevel = "Critical"
        case 2: m.memoryPressureLevel = "Warning"
        default: m.memoryPressureLevel = "Normal"
        }

        // Thermal & Power Telemetry (Apple Silicon safe)
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: m.thermalState = "Nominal"
        case .fair: m.thermalState = "Fair"
        case .serious: m.thermalState = "Serious"
        case .critical: m.thermalState = "Critical"
        @unknown default: m.thermalState = "Nominal"
        }
        m.lowPowerModeEnabled = ProcessInfo.processInfo.isLowPowerModeEnabled

        let pmCustomOut = runShell("/usr/bin/pmset", args: ["-g", "custom"])
        var inBatteryProfile = false
        for line in pmCustomOut.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("Battery Power:") {
                inBatteryProfile = true
            } else if trimmed.hasPrefix("AC Power:") {
                inBatteryProfile = false
            } else if inBatteryProfile {
                let parts = trimmed.split(whereSeparator: { $0.isWhitespace }).map(String.init)
                if parts.count >= 2 {
                    if parts[0] == "tcpkeepalive" {
                        m.tcpKeepAliveOnBattery = (parts[1] == "1")
                    } else if parts[0] == "powernap" {
                        m.powerNapOnBattery = (parts[1] == "1")
                    }
                }
            }
        }

        let assertionsOut = runShell("/usr/bin/pmset", args: ["-g", "assertions"])
        var activeAssertions: [String] = []
        for line in assertionsOut.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("pid ") && (trimmed.contains("PreventUserIdleSystemSleep") || trimmed.contains("PreventSystemSleep")) {
                if let parenOpen = trimmed.firstIndex(of: "("),
                   let parenClose = trimmed.firstIndex(of: ")"),
                   parenOpen < parenClose {
                    let holder = String(trimmed[trimmed.index(after: parenOpen)..<parenClose])
                    if !holder.isEmpty && !activeAssertions.contains(holder) {
                        activeAssertions.append(holder)
                    }
                }
            }
        }
        m.sleepPreventingAssertions = Array(activeAssertions.prefix(6))

        // Optional NVMe SMART wear via smartctl if installed
        if FileManager.default.fileExists(atPath: "/opt/homebrew/bin/smartctl") {
            let smartOut = runShell("/opt/homebrew/bin/smartctl", args: ["-j", "-a", "disk0"])
            if let data = smartOut.data(using: .utf8),
               let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let nvme = root["nvme_smart_health_information_log"] as? [String: Any] {
                m.ssdPercentageUsed = nvme["percentage_used"] as? Int
                m.ssdMediaErrors = nvme["media_errors"] as? Int
                if let unitsWritten = nvme["data_units_written"] as? Double {
                    m.ssdDataUnitsWrittenTB = (unitsWritten * 512_000.0) / 1_000_000_000_000.0
                }
            }
        }

        // Apple Silicon Architecture Audit (Running Rosetta 2 processes + /Applications Mach-O binary audit)
        var rosettaProcs: [String] = []
        var guiPids = Set<Int32>()
        if let snapshots = runningAppSnapshots {
            for app in snapshots {
                if app.isRosetta && !rosettaProcs.contains(app.name) {
                    rosettaProcs.append(app.name)
                }
                if app.isRegularGUIApp && app.pid > 0 {
                    guiPids.insert(app.pid)
                }
            }
        }
        m.rosettaRunningProcesses = rosettaProcs.sorted()

        var intelOnlyCount = 0
        var universalCount = 0
        if let appEntries = try? FileManager.default.contentsOfDirectory(atPath: "/Applications") {
            for entry in appEntries where entry.hasSuffix(".app") {
                let archs = inspectAppBundleArchitectures(at: "/Applications/\(entry)")
                if archs.hasX86 && !archs.hasArm64 {
                    intelOnlyCount += 1
                } else if archs.hasX86 && archs.hasArm64 {
                    universalCount += 1
                }
            }
        }
        m.intelOnlyAppsCount = intelOnlyCount
        m.universalAppsCount = universalCount

        // Top CPU/Sustained & Top RAM Processes
        m.topCPUProcesses = parseProcessList(runShell("/bin/ps", args: ["-Aceo", "pid,rss,pmem,pcpu,cputime,comm", "-r"]), guiPids: guiPids)
        m.topMemoryProcesses = parseProcessList(runShell("/bin/ps", args: ["-Aceo", "pid,rss,pmem,pcpu,cputime,comm", "-m"]), guiPids: guiPids)

        return m
    }

    nonisolated static func inspectAppBundleArchitectures(at appPath: String) -> (hasArm64: Bool, hasX86: Bool) {
        let infoPlistPath = "\(appPath)/Contents/Info.plist"
        var execName = URL(fileURLWithPath: appPath).deletingPathExtension().lastPathComponent
        if let plistData = FileManager.default.contents(atPath: infoPlistPath),
           let plist = try? PropertyListSerialization.propertyList(from: plistData, options: [], format: nil) as? [String: Any],
           let bundleExec = plist["CFBundleExecutable"] as? String,
           !bundleExec.isEmpty {
            execName = bundleExec
        }
        let execPath = "\(appPath)/Contents/MacOS/\(execName)"
        return machOArchitectures(at: execPath)
    }

    nonisolated static func machOArchitectures(at executablePath: String) -> (hasArm64: Bool, hasX86: Bool) {
        guard let fh = FileHandle(forReadingAtPath: executablePath) else { return (false, false) }
        defer { try? fh.close() }
        guard let data = try? fh.read(upToCount: 4096), data.count >= 8 else { return (false, false) }

        func readUInt32LE(_ offset: Int) -> UInt32 {
            data.withUnsafeBytes { raw in
                guard offset + 4 <= raw.count else { return 0 }
                return UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
            }
        }

        func readUInt32BE(_ offset: Int) -> UInt32 {
            data.withUnsafeBytes { raw in
                guard offset + 4 <= raw.count else { return 0 }
                return UInt32(bigEndian: raw.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
            }
        }

        var hasArm64 = false
        var hasX86 = false

        func recordCPU(_ cpuType: Int32) {
            if cpuType == CPU_TYPE_ARM64 {
                hasArm64 = true
            } else if cpuType == CPU_TYPE_X86_64 || cpuType == CPU_TYPE_X86 {
                hasX86 = true
            }
        }

        let magicLE = readUInt32LE(0)
        let magicBE = readUInt32BE(0)

        if magicLE == MH_MAGIC_64 || magicLE == MH_MAGIC {
            recordCPU(Int32(bitPattern: readUInt32LE(4)))
        } else if magicBE == MH_MAGIC_64 || magicBE == MH_MAGIC {
            recordCPU(Int32(bitPattern: readUInt32BE(4)))
        } else if magicBE == FAT_MAGIC || magicBE == FAT_MAGIC_64 {
            let stride = (magicBE == FAT_MAGIC_64) ? 32 : 20
            let archCount = Int(min(readUInt32BE(4), 64))
            for idx in 0..<archCount {
                let offset = 8 + idx * stride
                guard offset + 4 <= data.count else { break }
                recordCPU(Int32(bitPattern: readUInt32BE(offset)))
            }
        }

        return (hasArm64, hasX86)
    }

    nonisolated private static func parseProcessList(_ psOut: String, guiPids: Set<Int32> = []) -> [ProcessSummary] {
        let lines = psOut.components(separatedBy: .newlines).dropFirst()
        var procs: [ProcessSummary] = []
        for line in lines.prefix(6) {
            let parts = line.trimmingCharacters(in: .whitespaces).split(separator: " ", maxSplits: 5, omittingEmptySubsequences: true)
            if parts.count == 6 {
                let pid = Int32(parts[0]) ?? 0
                let rssKB = Double(parts[1]) ?? 0
                procs.append(ProcessSummary(
                    pid: pid,
                    name: String(parts[5]),
                    cpuPercent: "\(parts[3])%",
                    memPercent: "\(parts[2])%",
                    rssMB: rssKB / 1024.0,
                    cpuTime: String(parts[4]),
                    isGUIApp: guiPids.contains(pid)
                ))
            }
        }
        return procs
    }

    nonisolated private static func parseVmStatNumber(_ line: String) -> Double {
        let digits = line.filter { $0.isNumber }
        return Double(digits) ?? 0
    }

    nonisolated static func localSnapshotDates() -> [String] {
        let out = runShell("/usr/bin/tmutil", args: ["listlocalsnapshotdates", "/"])
        return out
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { $0.range(of: #"^\d{4}-\d{2}-\d{2}-\d{6}$"#, options: .regularExpression) != nil }
    }

    nonisolated static func collectRecommendations(homeDir: String) -> [CleanupRecommendation] {
        var list: [CleanupRecommendation] = []

        // 0. Check APFS Purgeable Space & Local Time Machine Snapshots
        let rootURL = URL(fileURLWithPath: "/")
        var purgeableBytes: Int64 = 0
        if let vals = try? rootURL.resourceValues(forKeys: [.volumeAvailableCapacityKey, .volumeAvailableCapacityForImportantUsageKey]) {
            let strictFree = Int64(vals.volumeAvailableCapacity ?? 0)
            let importantFree = vals.volumeAvailableCapacityForImportantUsage ?? strictFree
            purgeableBytes = max(0, importantFree - strictFree)
        }
        let snapshotDates = localSnapshotDates()
        if !snapshotDates.isEmpty {
            let snapCount = snapshotDates.count
            let effectiveSize = max(purgeableBytes, Int64(snapCount) * 100_000_000)
            let snapLabel = snapCount == 1 ? "1 local snapshot" : "\(snapCount) local snapshots"
            let previewDates = snapshotDates.suffix(4).joined(separator: ", ")
            let datesSummary = snapCount > 4 ? "APFS Snapshots (\(snapCount) total, latest: \(previewDates))" : "APFS Snapshots: \(previewDates)"
            list.append(CleanupRecommendation(
                id: "apfs-purgeable-snapshots",
                title: "macOS Purgeable Space & Time Machine Snapshots (\(snapLabel))",
                subtitle: "APFS local snapshots & system-managed purgeable blocks on /",
                explanation: "macOS retains hourly local Time Machine snapshots (\(snapLabel) currently on disk) and purgeable APFS cache space. Thinning local snapshots frees space without affecting external backup drives. The size shown is an estimate; the actual amount reclaimed depends on how much purgeable space is snapshot data.",
                path: datesSummary,
                sizeBytes: effectiveSize,
                category: .purgeableAndSnapshots,
                safety: .safe,
                actionType: .thinLocalSnapshots,
                isSelected: true
            ))
        } else if purgeableBytes >= 2_000_000_000 {
            list.append(CleanupRecommendation(
                id: "apfs-purgeable-non-snapshot",
                title: "APFS System-Managed Purgeable Space",
                subtitle: "Purgeable space on / (0 local snapshots)",
                explanation: "macOS is holding purgeable APFS blocks (iCloud Drive evictions, system caches, or APFS reclaimable space). macOS automatically reclaims this when free space gets low; click Reveal to inspect '/' storage in Finder.",
                path: "/System/Volumes/Data",
                sizeBytes: purgeableBytes,
                category: .purgeableAndSnapshots,
                safety: .review,
                actionType: .revealOnly,
                isSelected: false
            ))
        }

        let candidates: [(id: String, title: String, subtitle: String, explanation: String, path: String, category: RecommendationCategory, safety: SafetyLevel, action: CleanupRecommendation.ActionType, defaultSelected: Bool)] = [
            // 1. AI Clutter & Intelligence Caches
            (
                id: "ai-apple-intelligenceflow",
                title: "Apple Intelligence Flow Cache",
                subtitle: "On-device Apple Intelligence workflow cache",
                explanation: "Safe to clear; macOS rebuilds temporary intelligence caches automatically as needed.",
                path: "\(homeDir)/Library/Caches/com.apple.intelligenceflow.intelligenceflowd",
                category: .aiClutter,
                safety: .safe,
                action: .trashContents,
                defaultSelected: true
            ),
            (
                id: "ai-apple-visualintelligence",
                title: "Apple Visual Intelligence & E5 Bundle Cache",
                subtitle: "Compiled CoreML / Neural Engine model caches",
                explanation: "Safe to clear; macOS recompiles neural engine bundles on demand.",
                path: "\(homeDir)/Library/Caches/com.apple.VisualIntelligenceCore",
                category: .aiClutter,
                safety: .safe,
                action: .trashContents,
                defaultSelected: true
            ),
            (
                id: "ai-apple-e5rt",
                title: "Apple Neural Engine E5RT Bundle Cache",
                subtitle: "~/Library/Caches/com.apple.e5rt.e5bundlecache",
                explanation: "Temporary compiled ML model graph cache. Safe to purge.",
                path: "\(homeDir)/Library/Caches/com.apple.e5rt.e5bundlecache",
                category: .aiClutter,
                safety: .safe,
                action: .trashContents,
                defaultSelected: true
            ),
            (
                id: "ai-gemini-cache",
                title: "Google Gemini macOS App Cache",
                subtitle: "~/Library/Caches/com.google.GeminiMacOS",
                explanation: "Temporary cache files for the Gemini macOS app. Safe to clear.",
                path: "\(homeDir)/Library/Caches/com.google.GeminiMacOS",
                category: .aiClutter,
                safety: .safe,
                action: .trashContents,
                defaultSelected: true
            ),
            (
                id: "ai-codex-support",
                title: "Codex AI Application Support Store",
                subtitle: "~/Library/Application Support/Codex",
                explanation: "Local data and caches stored by Codex. Review before removing if you actively use Codex.",
                path: "\(homeDir)/Library/Application Support/Codex",
                category: .aiClutter,
                safety: .review,
                action: .trashContents,
                defaultSelected: false
            ),
            (
                id: "ai-ollama-models",
                title: "Ollama Local LLM Model Store",
                subtitle: "~/.ollama/models",
                explanation: "Downloaded local LLM weights for Ollama.",
                path: "\(homeDir)/.ollama",
                category: .aiClutter,
                safety: .review,
                action: .trashContents,
                defaultSelected: false
            ),
            (
                id: "ai-huggingface-cache",
                title: "HuggingFace Downloaded Models Cache",
                subtitle: "~/.cache/huggingface",
                explanation: "Cached AI weights and datasets downloaded from HuggingFace Hub.",
                path: "\(homeDir)/.cache/huggingface",
                category: .aiClutter,
                safety: .review,
                action: .trashContents,
                defaultSelected: false
            ),

            // 2. Developer & Xcode Caches
            (
                id: "xcode-device-support",
                title: "Xcode iOS DeviceSupport Symbols",
                subtitle: "Debug symbols downloaded when connecting iPhones/iPads to Xcode",
                explanation: "Safe to clean anytime you aren't actively debugging an iOS app in Xcode. If needed later, Xcode re-downloads symbols automatically.",
                path: "\(homeDir)/Library/Developer/Xcode/iOS DeviceSupport",
                category: .developer,
                safety: .safe,
                action: .trashContents,
                defaultSelected: true
            ),
            (
                id: "xcode-coresimulator",
                title: "Xcode CoreSimulator Caches & Devices",
                subtitle: "iOS Simulator runtime caches and virtual device data",
                explanation: "Safe to clean if you aren't actively testing inside the iOS Simulator.",
                path: "\(homeDir)/Library/Developer/CoreSimulator",
                category: .developer,
                safety: .safe,
                action: .trashContents,
                defaultSelected: true
            ),
            (
                id: "xcode-deriveddata",
                title: "Xcode DerivedData Build Cache",
                subtitle: "Intermediate build artifacts and indexes for Xcode projects",
                explanation: "100% safe to clean; Xcode rebuilds DerivedData cleanly the next time you compile a project.",
                path: "\(homeDir)/Library/Developer/Xcode/DerivedData",
                category: .developer,
                safety: .safe,
                action: .trashContents,
                defaultSelected: true
            ),
            (
                id: "xcode-archives",
                title: "Xcode App Store / Ad-Hoc Archives",
                subtitle: "~/Library/Developer/Xcode/Archives",
                explanation: "Archived app builds created for distribution. Review before removing if you still need older dSYMs or build archives.",
                path: "\(homeDir)/Library/Developer/Xcode/Archives",
                category: .developer,
                safety: .review,
                action: .revealOnly,
                defaultSelected: false
            ),
            (
                id: "xcode-previews",
                title: "Xcode SwiftUI Previews Cache",
                subtitle: "~/Library/Developer/Xcode/UserData/Previews",
                explanation: "Cached simulator data used for SwiftUI live previews. Safe to clear; Xcode recreates previews on demand.",
                path: "\(homeDir)/Library/Developer/Xcode/UserData/Previews",
                category: .developer,
                safety: .safe,
                action: .trashContents,
                defaultSelected: true
            ),
            (
                id: "xcode-watchos-support",
                title: "Xcode watchOS DeviceSupport Symbols",
                subtitle: "~/Library/Developer/Xcode/watchOS DeviceSupport",
                explanation: "Debug symbols downloaded for Apple Watch builds. Safe to clear when not actively debugging watchOS apps.",
                path: "\(homeDir)/Library/Developer/Xcode/watchOS DeviceSupport",
                category: .developer,
                safety: .safe,
                action: .trashContents,
                defaultSelected: true
            ),
            (
                id: "xcode-tvos-support",
                title: "Xcode tvOS DeviceSupport Symbols",
                subtitle: "~/Library/Developer/Xcode/tvOS DeviceSupport",
                explanation: "Debug symbols downloaded for Apple TV builds. Safe to clear when not actively debugging tvOS apps.",
                path: "\(homeDir)/Library/Developer/Xcode/tvOS DeviceSupport",
                category: .developer,
                safety: .safe,
                action: .trashContents,
                defaultSelected: true
            ),
            (
                id: "xcode-visionos-support",
                title: "Xcode visionOS DeviceSupport Symbols",
                subtitle: "~/Library/Developer/Xcode/visionOS DeviceSupport",
                explanation: "Debug symbols downloaded for visionOS builds. Safe to clear when not actively debugging visionOS apps.",
                path: "\(homeDir)/Library/Developer/Xcode/visionOS DeviceSupport",
                category: .developer,
                safety: .safe,
                action: .trashContents,
                defaultSelected: true
            ),

            // 3. System Junk, App Caches & Logs
            (
                id: "homebrew-cache",
                title: "Homebrew Package Download Cache",
                subtitle: "Cached installers (.tar.gz / .bottle) from past brew installs",
                explanation: "Runs 'brew cleanup --prune=all' and removes old package download archives. Installed packages are unaffected.",
                path: "\(homeDir)/Library/Caches/Homebrew",
                category: .cachesAndLogs,
                safety: .safe,
                action: .brewCleanup,
                defaultSelected: true
            ),
            (
                id: "google-cache",
                title: "Google & Chrome Local Cache",
                subtitle: "Browser and updater cache files in ~/Library/Caches/Google",
                explanation: "Clears temporary cached web/updater files without touching your bookmarks, passwords, or history.",
                path: "\(homeDir)/Library/Caches/Google",
                category: .cachesAndLogs,
                safety: .safe,
                action: .trashContents,
                defaultSelected: true
            ),
            (
                id: "chrome-service-worker-cache",
                title: "Chrome Service Worker & CacheStorage",
                subtitle: "~/Library/Application Support/Google/Chrome/Default/Service Worker/CacheStorage",
                explanation: "Cached offline web-app bundles inside Chrome. Safe to clear; web apps re-cache assets when opened.",
                path: "\(homeDir)/Library/Application Support/Google/Chrome/Default/Service Worker/CacheStorage",
                category: .cachesAndLogs,
                safety: .safe,
                action: .trashContents,
                defaultSelected: false
            ),
            (
                id: "chrome-code-cache",
                title: "Chrome V8 JavaScript Code Cache",
                subtitle: "~/Library/Application Support/Google/Chrome/Default/Code Cache",
                explanation: "Compiled JavaScript/WebAssembly bytecode cache stored by Chrome. Safe to clear when Chrome is closed.",
                path: "\(homeDir)/Library/Application Support/Google/Chrome/Default/Code Cache",
                category: .cachesAndLogs,
                safety: .safe,
                action: .trashContents,
                defaultSelected: false
            ),
            (
                id: "geoservices-cache",
                title: "Apple Maps & GeoServices Cache",
                subtitle: "~/Library/Caches/GeoServices",
                explanation: "Temporary map tile and location lookup cache. Safe to clean.",
                path: "\(homeDir)/Library/Caches/GeoServices",
                category: .cachesAndLogs,
                safety: .safe,
                action: .trashContents,
                defaultSelected: true
            ),
            (
                id: "cloudkit-cache",
                title: "CloudKit Local Metadata Cache",
                subtitle: "~/Library/Caches/CloudKit",
                explanation: "Temporary local sync cache for CloudKit. Safe to clear; macOS re-syncs active CloudKit metadata automatically.",
                path: "\(homeDir)/Library/Caches/CloudKit",
                category: .cachesAndLogs,
                safety: .safe,
                action: .trashContents,
                defaultSelected: true
            ),
            (
                id: "sentry-crash-cache",
                title: "Sentry & Third-Party App Crash Cache",
                subtitle: "~/Library/Caches/SentryCrash",
                explanation: "Leftover crash report caches from third-party apps (such as BetterDisplay). Safe to remove.",
                path: "\(homeDir)/Library/Caches/SentryCrash",
                category: .cachesAndLogs,
                safety: .safe,
                action: .trashContents,
                defaultSelected: true
            ),
            (
                id: "user-logs",
                title: "User Application & Crash Logs",
                subtitle: "Old diagnostic and crash log files in ~/Library/Logs",
                explanation: "Safe to remove old log files once your system is running normally.",
                path: "\(homeDir)/Library/Logs",
                category: .cachesAndLogs,
                safety: .safe,
                action: .trashContents,
                defaultSelected: true
            ),
            (
                id: "saved-app-state",
                title: "Saved Application Window States",
                subtitle: "~/Library/Saved Application State",
                explanation: "Stores temporary window positions from closed apps. Safe to clean to fix stuck app windows or reclaim space.",
                path: "\(homeDir)/Library/Saved Application State",
                category: .cachesAndLogs,
                safety: .safe,
                action: .trashContents,
                defaultSelected: false
            ),

            // 4. Mail & Messages Attachments (bounded fast enumerator; Apple containers excluded)
            (
                id: "mail-storage",
                title: "Apple Mail Local Mailbox Store",
                subtitle: "~/Library/Mail",
                explanation: "Local cached emails and attachments. Click Reveal in Finder to inspect before removing anything.",
                path: "\(homeDir)/Library/Mail",
                category: .mailAndMessages,
                safety: .caution,
                action: .revealOnly,
                defaultSelected: false
            ),
            (
                id: "messages-attachments",
                title: "Messages (iMessage) Local Attachments",
                subtitle: "~/Library/Messages/Attachments",
                explanation: "Photos, videos, and files sent or received in Messages. Reveal in Finder to review or clean old media.",
                path: "\(homeDir)/Library/Messages/Attachments",
                category: .mailAndMessages,
                safety: .review,
                action: .revealOnly,
                defaultSelected: false
            ),

            // 5. Trash Bins
            (
                id: "user-trash",
                title: "macOS User Trash Bin (~/.Trash)",
                subtitle: "Files currently sitting in your Trash waiting to be permanently emptied",
                explanation: "Emptying the Trash permanently removes items currently in ~/.Trash.",
                path: "\(homeDir)/.Trash",
                category: .trashBins,
                safety: .review,
                action: .emptyTrash,
                defaultSelected: false
            ),

            // 6. VM Bundles & Known App Clutter (outside TCC-protected Containers / Mobile Documents)
            (
                id: "vmware-fusion-vms",
                title: "VMware Fusion Virtual Machines",
                subtitle: "~/Virtual Machines.localized",
                explanation: "Virtual machine bundles stored by VMware Fusion. Reveal in Finder to review large VM images.",
                path: "\(homeDir)/Virtual Machines.localized",
                category: .appStorage,
                safety: .review,
                action: .revealOnly,
                defaultSelected: false
            ),
            (
                id: "cleanmymac-app",
                title: "CleanMyMac 5 Application",
                subtitle: "/Applications/CleanMyMac_5.app",
                explanation: "Use the 'App Uninstaller' tab to cleanly remove CleanMyMac 5 along with all of its background daemons and helpers.",
                path: "/Applications/CleanMyMac_5.app",
                category: .appStorage,
                safety: .review,
                action: .trashItem,
                defaultSelected: false
            ),

            // 7. Downloads & Device Backups
            (
                id: "ios-backups",
                title: "Local iPhone / iPad USB Backups",
                subtitle: "MobileSync backups stored locally on this Mac",
                explanation: "Local Finder USB backups of iPhones or iPads. Keep this unless you back up exclusively to iCloud or want to remove old device backups via Finder.",
                path: "\(homeDir)/Library/Application Support/MobileSync/Backup",
                category: .downloadsAndBackups,
                safety: .caution,
                action: .revealOnly,
                defaultSelected: false
            ),
            (
                id: "downloads-folder",
                title: "Downloads Folder Review",
                subtitle: "Downloaded archives, installers, media, and documents in ~/Downloads",
                explanation: "Click 'Reveal in Finder' or use the 'Large & Duplicate Files' tab to review and clean up large downloads.",
                path: "\(homeDir)/Downloads",
                category: .downloadsAndBackups,
                safety: .review,
                action: .revealOnly,
                defaultSelected: false
            )
        ]

        var coveredPaths = Set<String>()
        for c in candidates {
            coveredPaths.insert(URL(fileURLWithPath: c.path).standardized.path)
            let bytes = fastDirectorySizeBytes(c.path, maxEntries: 50_000, maxDepth: 8)
            // Show Trash even if small (> 100 KB), and other items if > 500 KB
            let minBytes: Int64 = (c.category == .trashBins) ? 100_000 : 500_000
            if bytes >= minBytes {
                list.append(CleanupRecommendation(
                    id: c.id,
                    title: c.title,
                    subtitle: c.subtitle,
                    explanation: c.explanation,
                    path: c.path,
                    sizeBytes: bytes,
                    category: c.category,
                    safety: c.safety,
                    actionType: c.action,
                    isSelected: c.defaultSelected
                ))
            }
        }

        // Dynamically scan ~/Library/Caches for any other caches >= 5 MB not already listed
        let userCachesDir = "\(homeDir)/Library/Caches"
        if let cacheEntries = try? FileManager.default.contentsOfDirectory(atPath: userCachesDir) {
            for entry in cacheEntries {
                if entry == "com.chip.maccare" || entry.hasPrefix(".") { continue }
                let fullPath = URL(fileURLWithPath: "\(userCachesDir)/\(entry)").standardized.path
                if coveredPaths.contains(fullPath) { continue }
                coveredPaths.insert(fullPath)
                let bytes = fastDirectorySizeBytes(fullPath, maxEntries: 25_000, maxDepth: 6)
                if bytes >= 5_000_000 {
                    list.append(CleanupRecommendation(
                        id: "dyn-cache-\(entry.lowercased())",
                        title: "App / Service Cache: \(entry)",
                        subtitle: "~/Library/Caches/\(entry)",
                        explanation: "Temporary application or macOS service cache in ~/Library/Caches. Safe to clean when the app is closed.",
                        path: fullPath,
                        sizeBytes: bytes,
                        category: .cachesAndLogs,
                        safety: .safe,
                        actionType: .trashContents,
                        isSelected: true
                    ))
                }
            }
        }

        // Dynamically scan ~/.cache with bounded depth & fast enumerator for large CLI/AI/compiler caches >= 25 MB
        let dotCacheDir = "\(homeDir)/.cache"
        if let dotEntries = try? FileManager.default.contentsOfDirectory(atPath: dotCacheDir) {
            for entry in dotEntries where !entry.hasPrefix(".") {
                let fullPath = URL(fileURLWithPath: "\(dotCacheDir)/\(entry)").standardized.path
                if coveredPaths.contains(fullPath) { continue }
                coveredPaths.insert(fullPath)
                let bytes = fastDirectorySizeBytes(fullPath, maxEntries: 15_000, maxDepth: 6)
                if bytes >= 25_000_000 {
                    let lower = entry.lowercased()
                    let isAI = lower.contains("codex") || lower.contains("huggingface") || lower.contains("outlines") || lower.contains("ollama") || lower.contains("lmstudio") || lower.contains("torch") || lower.contains("whisper")
                    let isDev = lower.contains("clang") || lower.contains("go-build") || lower.contains("cargo") || lower.contains("pip") || lower.contains("npm") || lower.contains("uv")
                    let category: RecommendationCategory = isAI ? .aiClutter : (isDev ? .developer : .cachesAndLogs)
                    list.append(CleanupRecommendation(
                        id: "dyn-dotcache-\(lower)",
                        title: "User Tool Cache: ~/.cache/\(entry)",
                        subtitle: "CLI / AI / Developer cache in ~/.cache",
                        explanation: "Cached tool/runtime artifacts in ~/.cache/\(entry). Review before trashing to avoid re-downloading large runtimes or model weights.",
                        path: fullPath,
                        sizeBytes: bytes,
                        category: category,
                        safety: .review,
                        actionType: .trashContents,
                        isSelected: false
                    ))
                }
            }
        }

        return list.sorted { $0.sizeBytes > $1.sizeBytes }
    }

    /// Explicit opt-in scan for heavy ~/Library/Mobile Documents, ~/Library/Application Support/*,
    /// and non-Apple ~/Library/Containers/* (>= 250 MB). Never runs automatically on app launch.
    nonisolated static func collectHeavyStorageRecommendations(
        homeDir: String,
        excludingPaths: Set<String>
    ) -> [CleanupRecommendation] {
        var list: [CleanupRecommendation] = []
        var covered = excludingPaths

        let icloudPath = URL(fileURLWithPath: "\(homeDir)/Library/Mobile Documents").standardized.path
        covered.insert(icloudPath)
        let icloudBytes = directorySizeBytes(icloudPath)
        if icloudBytes >= 250_000_000 {
            list.append(CleanupRecommendation(
                id: "icloud-drive-cache",
                title: "iCloud Drive Local Cache (Mobile Documents)",
                subtitle: "~/Library/Mobile Documents",
                explanation: "Locally downloaded iCloud Drive files. Use 'Remove Download' in Finder rather than deleting files here.",
                path: icloudPath,
                sizeBytes: icloudBytes,
                category: .appStorage,
                safety: .caution,
                actionType: .revealOnly,
                isSelected: false
            ))
        }

        let largeContainerParents: [(dir: String, label: String, isContainer: Bool)] = [
            ("\(homeDir)/Library/Application Support", "Application Support", false),
            ("\(homeDir)/Library/Containers", "Sandboxed App Container", true)
        ]

        for target in largeContainerParents {
            guard let entries = try? FileManager.default.contentsOfDirectory(atPath: target.dir) else { continue }
            for entry in entries where !entry.hasPrefix(".") {
                if entry == "MacCare" || entry == "com.chip.maccare" { continue }
                if entry.hasPrefix("com.apple.") { continue }

                let fullPath = URL(fileURLWithPath: "\(target.dir)/\(entry)").standardized.path
                if covered.contains(fullPath) { continue }
                if covered.contains(where: { $0.hasPrefix(fullPath + "/") }) { continue }

                var resolvedName = entry
                if target.isContainer {
                    let metaPath = "\(fullPath)/.com.apple.containermanagerd.metadata.plist"
                    if let meta = NSDictionary(contentsOfFile: metaPath),
                       let mcId = meta["MCMMetadataIdentifier"] as? String,
                       !mcId.isEmpty {
                        if mcId.hasPrefix("com.apple.") { continue }
                        resolvedName = mcId
                    }
                }

                let bytes = directorySizeBytes(fullPath)
                if bytes >= 250_000_000 {
                    list.append(CleanupRecommendation(
                        id: "dyn-appstore-\(resolvedName.lowercased())-\(entry.prefix(8))",
                        title: "Large \(target.label): \(resolvedName)",
                        subtitle: fullPath.replacingOccurrences(of: homeDir, with: "~"),
                        explanation: "Heavy app data or offline container storage on your SSD. Click 'Reveal in Finder' or manage inside the app before deleting.",
                        path: fullPath,
                        sizeBytes: bytes,
                        category: .appStorage,
                        safety: .review,
                        actionType: .revealOnly,
                        isSelected: false
                    ))
                }
            }
        }

        return list.sorted { $0.sizeBytes > $1.sizeBytes }
    }

    nonisolated static func fastDirectorySizeBytes(
        _ path: String,
        maxEntries: Int = 50_000,
        maxDepth: Int? = nil
    ) -> Int64 {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: path, isDirectory: &isDir) else { return 0 }
        let rootURL = URL(fileURLWithPath: path)
        if !isDir.boolValue {
            let vals = try? rootURL.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .fileSizeKey])
            return Int64(vals?.totalFileAllocatedSize ?? vals?.fileAllocatedSize ?? vals?.fileSize ?? 0)
        }

        guard let enumerator = fm.enumerator(
            at: rootURL,
            includingPropertiesForKeys: [.isRegularFileKey, .totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .fileSizeKey],
            options: []
        ) else { return 0 }

        var total: Int64 = 0
        var visited = 0
        while let itemURL = enumerator.nextObject() as? URL {
            visited += 1
            if visited > maxEntries { break }
            if let vals = try? itemURL.resourceValues(forKeys: [.isRegularFileKey, .totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .fileSizeKey]),
               vals.isRegularFile == true {
                total += Int64(vals.totalFileAllocatedSize ?? vals.fileAllocatedSize ?? vals.fileSize ?? 0)
            }
            if let maxDepth = maxDepth, enumerator.level >= maxDepth {
                enumerator.skipDescendants()
            }
        }
        return total
    }

    nonisolated static func directorySizeBytes(_ path: String) -> Int64 {
        guard FileManager.default.fileExists(atPath: path) else { return 0 }
        let out = runShell("/usr/bin/du", args: ["-sk", path])
        guard let firstLine = out.components(separatedBy: .newlines).first,
              let kbStr = firstLine.split(separator: "\t").first,
              let kb = Int64(kbStr.trimmingCharacters(in: .whitespaces)) else {
            return 0
        }
        return kb * 1024
    }

    nonisolated static func collectSecurityAudit(homeDir: String) -> SecurityAudit {
        var audit = SecurityAudit()

        let csrOut = runShell("/usr/bin/csrutil", args: ["status"])
        audit.sipEnabled = csrOut.lowercased().contains("enabled")

        let spctlOut = runShell("/usr/sbin/spctl", args: ["--status"])
        audit.gatekeeperEnabled = spctlOut.lowercased().contains("enabled")

        audit.touchIDAvailable = TouchIDManager.checkHardwareAvailable()
        audit.touchIDEnrolled = TouchIDManager.checkBiometricsEnrolled()
        audit.sudoTouchIDConfigured = TouchIDManager.getSudoTouchIDStatus() == .enabled

        if let xpDict = NSDictionary(contentsOfFile: "/Library/Apple/System/Library/CoreServices/XProtect.bundle/Contents/Info.plist"),
           let ver = xpDict["CFBundleShortVersionString"] as? String {
            audit.xprotectVersion = "v\(ver)"
        } else {
            audit.xprotectVersion = "Active"
        }

        if let xpRemDict = NSDictionary(contentsOfFile: "/Library/Apple/System/Library/CoreServices/XProtect.app/Contents/Info.plist"),
           let ver = xpRemDict["CFBundleShortVersionString"] as? String {
            audit.xprotectPayloadsVersion = "v\(ver)"
        } else {
            audit.xprotectPayloadsVersion = "Active"
        }

        if let attrs = try? FileManager.default.attributesOfItem(atPath: "/Library/Apple/System/Library/CoreServices/XProtect.bundle/Contents/Info.plist"),
           let modDate = attrs[.modificationDate] as? Date {
            audit.xprotectLastUpdated = modDate.formatted(date: .abbreviated, time: .omitted)
        }

        var items: [StartupItem] = []

        // 1. Collect macOS Login Items via System Events
        let loginOut = runShell("/usr/bin/osascript", args: ["-e", "tell application \"System Events\" to get the name of every login item"])
        let loginNames = loginOut
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .components(separatedBy: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        for loginName in loginNames {
            let appCandidate = "/Applications/\(loginName).app"
            let (trusted, vendor) = classifyLoginItem(loginName)
            items.append(StartupItem(
                name: loginName,
                scope: "macOS Login Item",
                kind: .loginItem,
                path: FileManager.default.fileExists(atPath: appCandidate) ? appCandidate : "/Applications",
                isKnownTrusted: trusted,
                vendor: vendor,
                modifiedDate: "Active at Login"
            ))
        }

        // 2. Collect LaunchAgents & LaunchDaemons + active running/KeepAlive telemetry
        let launchctlListOut = runShell("/bin/launchctl", args: ["list"])
        var runningLabels = Set<String>()
        for line in launchctlListOut.components(separatedBy: .newlines).dropFirst() {
            let parts = line.split(whereSeparator: { $0.isWhitespace }).map(String.init)
            if parts.count >= 3 {
                let pidCol = parts[0]
                let labelCol = parts[2]
                if pidCol != "-" {
                    runningLabels.insert(labelCol)
                }
            }
        }

        let directories: [(String, String, StartupItemKind)] = [
            ("\(homeDir)/Library/LaunchAgents", "User LaunchAgent", .userAgent),
            ("/Library/LaunchAgents", "System LaunchAgent", .systemAgent),
            ("/Library/LaunchDaemons", "System LaunchDaemon", .systemDaemon)
        ]

        let fm = FileManager.default
        for (dirPath, scope, kind) in directories {
            guard let files = try? fm.contentsOfDirectory(atPath: dirPath) else { continue }
            for file in files where file.hasSuffix(".plist") {
                let fullPath = "\(dirPath)/\(file)"
                let (trusted, vendor) = classifyStartupItem(file)
                var dateStr = ""
                if let attrs = try? fm.attributesOfItem(atPath: fullPath),
                   let mod = attrs[.modificationDate] as? Date {
                    dateStr = mod.formatted(date: .abbreviated, time: .omitted)
                }
                let plistDict = NSDictionary(contentsOfFile: fullPath) as? [String: Any]
                let label = (plistDict?["Label"] as? String) ?? file.replacingOccurrences(of: ".plist", with: "")
                let keepAliveVal = plistDict?["KeepAlive"]
                let isKeepAlive = (keepAliveVal as? Bool) == true || (keepAliveVal is [String: Any])
                let isRunning: Bool? = runningLabels.contains(label) ? true : (kind == .userAgent ? false : nil)

                items.append(StartupItem(
                    name: file,
                    scope: scope,
                    kind: kind,
                    path: fullPath,
                    isKnownTrusted: trusted,
                    vendor: vendor,
                    modifiedDate: dateStr,
                    isRunning: isRunning,
                    isKeepAlive: isKeepAlive
                ))
            }
        }
        audit.startupItems = items
        return audit
    }

    nonisolated private static func classifyLoginItem(_ name: String) -> (Bool, String) {
        let lower = name.lowercased()
        if lower.contains("topnotch") { return (true, "TopNotch (Menu Bar Utility)") }
        if lower.contains("betterdisplay") { return (true, "BetterDisplay") }
        if lower.contains("gemini") { return (true, "Google Gemini Launcher") }
        if lower.contains("aldente") { return (true, "AppHouseKitchen (AlDente)") }
        if lower.contains("alfred") { return (true, "Running with Crayons (Alfred)") }
        if lower.contains("shottr") { return (true, "Shottr Screenshot Utility") }
        if lower.contains("istat") { return (true, "Bjango (iStat Menus)") }
        return (false, "User Login Item — Review")
    }

    nonisolated private static func classifyStartupItem(_ filename: String) -> (Bool, String) {
        let lower = filename.lowercased()
        if lower.hasPrefix("com.bjango.istatmenus") { return (true, "Bjango (iStat Menus)") }
        if lower.hasPrefix("com.apphousekitchen.aldente") { return (true, "AppHouseKitchen (AlDente Pro)") }
        if lower.hasPrefix("com.google.") { return (true, "Google LLC") }
        if lower.hasPrefix("com.adobe.") { return (true, "Adobe Inc.") }
        if lower.hasPrefix("com.docker.") { return (true, "Docker Inc.") }
        if lower.hasPrefix("net.tunnelblick.") { return (true, "Tunnelblick VPN") }
        if lower.hasPrefix("org.xquartz.") { return (true, "XQuartz Project") }
        if lower.hasPrefix("com.macpaw.cleanmymac") { return (true, "MacPaw (CleanMyMac 5)") }
        if lower.hasPrefix("com.chip.maccare") { return (true, "MacCare Weekly Schedule") }
        return (false, "Unrecognized / Review")
    }

    nonisolated static func runShell(_ executable: String, args: [String]) -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = args
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do {
            try process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return String(data: data, encoding: .utf8) ?? ""
        } catch {
            return ""
        }
    }
}
