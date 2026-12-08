import Foundation

@main
enum CoreLogicTests {
    static var failures = 0
    static var checks = 0

    static func expect(_ condition: Bool, _ message: String) {
        checks += 1
        if !condition {
            failures += 1
            print("  FAIL: \(message)")
        }
    }

    static func main() {
        print("Running CoreLogicTests...")

        // 1. AppUninstaller.matchesAppEntry: prevent false positives while matching real artifacts
        print("• AppUninstaller false-positive & matching rules")
        expect(
            AppUninstaller.matchesAppEntry("com.apple.dt.Xcode.plist", appName: "Code", bundleId: "com.microsoft.VSCode", appPath: "/Applications/Visual Studio Code.app") == false,
            "short/generic 'Code' must not match unrelated Xcode plist"
        )
        expect(
            AppUninstaller.matchesAppEntry("com.example.NotesSync.plist", appName: "Notes", bundleId: "com.apple.Notes", appPath: "/Applications/Notes.app") == false,
            "generic 'Notes' must not substring-match unrelated 'NotesSync'"
        )
        expect(
            AppUninstaller.matchesAppEntry("com.apple.dt.instruments.plist", appName: "Xcode", bundleId: "com.apple.dt.Xcode", appPath: "/Applications/Xcode.app") == false,
            "4-part bundle ID 'com.apple.dt.Xcode' must not match sibling 'com.apple.dt.instruments'"
        )
        expect(
            AppUninstaller.matchesAppEntry("com.macpaw.CleanMyMac5.plist", appName: "Gemini 2", bundleId: "com.macpaw.site.Gemini2", appPath: "/Applications/Gemini 2.app") == false,
            "non-CleanMyMac MacPaw app must not match CleanMyMac artifacts"
        )
        expect(
            AppUninstaller.matchesAppEntry("com.macpaw.CleanMyMac5.Agent.plist", appName: "CleanMyMac_5", bundleId: "com.macpaw.CleanMyMac5", appPath: "/Applications/CleanMyMac_5.app") == true,
            "exact bundle prefix should match CleanMyMac5 agent plist"
        )
        expect(
            AppUninstaller.matchesAppEntry("group.com.vendor.SuperWidget", appName: "SuperWidget", bundleId: "com.vendor.SuperWidget", appPath: "/Applications/SuperWidget.app") == true,
            "Apple group container prefix should match bundle ID"
        )
        expect(
            AppUninstaller.matchesAppEntry("UTM.savedState", appName: "UTM", bundleId: "com.utmapp.UTM", appPath: "/Applications/UTM.app") == false,
            "3-char app name 'UTM' matches via bundleId, not short-name heuristic"
        )
        expect(
            AppUninstaller.matchesAppEntry("com.utmapp.UTM.plist", appName: "UTM", bundleId: "com.utmapp.UTM", appPath: "/Applications/UTM.app") == true,
            "bundleId should match UTM plist"
        )

        // 2. MalwareScanner.parseYaraStdout: reject error lines, accept real hits
        print("• MalwareScanner YARA stdout parser")
        let noisyStdout = """
        error scanning /Library/Application Support/com.apple.TCC/TCC.db: could not open file
        /tmp/rules.yar(12): error: duplicated identifier "TestRule"
        warning: deprecated syntax
        XProtect_OSX_BadRule /Users/chip/Downloads/evil.bin
        Community_AMOS_Stealer /Users/chip/Library/Application Support/MacCare/signatures/macos_community_threats.yar
        """
        let yaraHits = MalwareScanner.parseYaraStdout(noisyStdout, engineName: "Apple XProtect YARA")
        expect(yaraHits.count == 1, "should keep exactly 1 real hit and ignore error/warning/self-signature lines (got \(yaraHits.count))")
        expect(yaraHits.first?.ruleName == "XProtect_OSX_BadRule", "rule name should match XProtect_OSX_BadRule")
        expect(yaraHits.first?.filePath == "/Users/chip/Downloads/evil.bin", "path should match /Users/chip/Downloads/evil.bin")

        // 3. AppUpdater Sparkle XML & version comparator
        print("• AppUpdater Sparkle XML & semver comparison")
        let malformedXML = "</sparkle:shortVersionString><sparkle:shortVersionString>1.0</sparkle:shortVersionString>"
        expect(AppUpdater.parseHighestSparkleVersion(from: malformedXML) == "1.0", "malformed closing-before-opening tag must not crash")

        let multiItemXML = """
        <rss><channel>
          <item><enclosure sparkle:shortVersionString="2.1.0" /></item>
          <item><enclosure sparkle:shortVersionString="2.4.2" /></item>
          <item><enclosure sparkle:shortVersionString="2.3.9" /></item>
        </channel></rss>
        """
        expect(AppUpdater.parseHighestSparkleVersion(from: multiItemXML) == "2.4.2", "should pick highest Sparkle version regardless of feed order")
        expect(AppUpdater.isVersionNewer("2.0.0", than: "2.0.0-beta.1") == true, "stable 2.0.0 should be newer than 2.0.0-beta.1")
        expect(AppUpdater.isVersionNewer("2.0.0-beta.1", than: "2.0.0") == false, "2.0.0-beta.1 must not be newer than stable 2.0.0")
        expect(AppUpdater.isVersionNewer("2.5", than: "2.5") == false, "identical versions must not be marked newer")

        // 4. SystemScanner MacBook Air telemetry parsers & alert thresholds
        print("• SystemScanner Air telemetry parsers & health alerts")
        let parsedSwap = SystemScanner.parseSwapUsage("total = 4096.00M  used = 3120.00M  free = 976.00M  (encrypted)")
        expect(abs(parsedSwap.totalGB - 4.0) < 0.01, "4096.00M swap total should parse to 4.0 GB")
        expect(abs(parsedSwap.usedGB - (3120.0 / 1024.0)) < 0.01, "3120.00M swap used should parse to ~3.05 GB")

        let tempFromCentiKelvin = SystemScanner.parseBatteryTemperatureC(rawValue: 30415) // 31.0 C
        expect(tempFromCentiKelvin != nil && abs(tempFromCentiKelvin! - 31.0) < 0.1, "centi-Kelvin 30415 should parse to 31.0 C")
        let tempFromCentiC = SystemScanner.parseBatteryTemperatureC(rawValue: 3250) // 32.5 C
        expect(tempFromCentiC != nil && abs(tempFromCentiC! - 32.5) < 0.1, "centi-Celsius 3250 should parse to 32.5 C")

        var metrics = SystemMetrics()
        metrics.diskTotalBytes = 250_000_000_000
        metrics.diskFreeBytes = 15_000_000_000
        metrics.memorySwapUsedGB = 2.5
        metrics.thermalState = "Serious"
        var sec = SecurityAudit()
        sec.sipEnabled = true
        sec.gatekeeperEnabled = true
        let alerts = SystemScanner.evaluateHealthAlerts(metrics: metrics, security: sec)
        expect(alerts.count == 3, "should flag Low SSD, High Swap, and Serious Thermal alerts (got \(alerts.count))")

        // 5. Backward-compatible Codable decoding of legacy v2.0 JSON
        print("• Backward-compatible JSON decoding")
        let legacyConfigJSON = #"{"isEnabled":true,"weekday":1,"hour":10,"minute":0}"#.data(using: .utf8)!
        let decodedSchedule = try? JSONDecoder().decode(ScheduleConfig.self, from: legacyConfigJSON)
        expect(decodedSchedule?.frequency == .weekly, "legacy ScheduleConfig without frequency field should default to .weekly")

        let legacyStartupJSON = #"{"name":"Helper","scope":"User LaunchAgent","kind":"User LaunchAgent","path":"/tmp/a.plist","isKnownTrusted":true,"vendor":"Test","modifiedDate":"Today"}"#.data(using: .utf8)!
        let decodedStartup = try? JSONDecoder().decode(StartupItem.self, from: legacyStartupJSON)
        expect(decodedStartup?.isRunning == nil && decodedStartup?.isKeepAlive == false, "legacy StartupItem JSON should decode cleanly with default fields")

        let legacyProcJSON = #"{"name":"Safari","cpuPercent":"1.2%","memPercent":"4.5%"}"#.data(using: .utf8)!
        let decodedProc = try? JSONDecoder().decode(ProcessSummary.self, from: legacyProcJSON)
        expect(decodedProc?.pid == 0 && decodedProc?.isGUIApp == false, "legacy ProcessSummary JSON should decode with pid=0 and isGUIApp=false")

        let modernProcJSON = #"{"pid":4242,"name":"Xcode","cpuPercent":"12.0%","memPercent":"8.1%","rssMB":512.0,"cpuTime":"01:02","isGUIApp":true}"#.data(using: .utf8)!
        let decodedModernProc = try? JSONDecoder().decode(ProcessSummary.self, from: modernProcJSON)
        expect(decodedModernProc?.pid == 4242 && decodedModernProc?.isGUIApp == true, "ProcessSummary JSON with isGUIApp=true should decode cleanly")

        // 6. Thread-safe Mach-O architecture inspection
        print("• SystemScanner Mach-O architecture inspection")
        let lsArchs = SystemScanner.machOArchitectures(at: "/bin/ls")
        expect(lsArchs.hasArm64 == true, "/bin/ls should report arm64 slice")
        let missingArchs = SystemScanner.machOArchitectures(at: "/nonexistent/binary/path")
        expect(missingArchs.hasArm64 == false && missingArchs.hasX86 == false, "missing binary should report no architectures")

        // 7. Startup recommendation exclusions & Apple container TCC safety
        print("• Startup collectRecommendations & heavy container exclusions")
        let fakeHome = FileManager.default.temporaryDirectory.appendingPathComponent("MacCareTest-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: fakeHome) }
        try? FileManager.default.createDirectory(atPath: "\(fakeHome)/Library/Containers/com.apple.Safari", withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(atPath: "\(fakeHome)/Library/Mobile Documents", withIntermediateDirectories: true)
        let startupRecs = SystemScanner.collectRecommendations(homeDir: fakeHome)
        expect(!startupRecs.contains(where: { $0.id == "icloud-drive-cache" || $0.id.hasPrefix("dyn-appstore-") }), "startup collectRecommendations must not auto-scan Mobile Documents, Containers, or Application Support")
        let heavyRecs = SystemScanner.collectHeavyStorageRecommendations(homeDir: fakeHome, excludingPaths: [])
        expect(!heavyRecs.contains(where: { $0.path.contains("com.apple.Safari") }), "heavy storage scan must exclude com.apple.* containers")

        print("\n\(checks - failures)/\(checks) checks passed")
        if failures > 0 {
            exit(1)
        }
    }
}
