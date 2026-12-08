import Foundation
import AppKit
import CryptoKit
@MainActor
final class AppUninstaller: ObservableObject {
    @Published var installedApps: [InstalledAppInfo] = []
    @Published var selectedApp: InstalledAppInfo?
    @Published var associatedFiles: [AssociatedAppInfoGroup] = []
    @Published var flatAssociatedFiles: [AssociatedAppFile] = []
    @Published var isScanningApps: Bool = false
    @Published var isScanningDetails: Bool = false
    @Published var isUninstalling: Bool = false
    @Published var statusMessage: String?

    struct AssociatedAppInfoGroup: Identifiable {
        var id: String { kind.rawValue }
        let kind: AssociatedFileKind
        var files: [AssociatedAppFile]
    }

    private let homeDir = FileManager.default.homeDirectoryForCurrentUser.path
    private var scanGeneration: UInt64 = 0

    func loadInstalledApps() async {
        guard !isScanningApps else { return }
        isScanningApps = true
        let home = homeDir

        let apps = await Task.detached(priority: .userInitiated) { () -> [InstalledAppInfo] in
            let dirs = ["/Applications", "\(home)/Applications"]
            var discovered: [InstalledAppInfo] = []
            let fm = FileManager.default

            for dir in dirs {
                guard let items = try? fm.contentsOfDirectory(atPath: dir) else { continue }
                for item in items where item.hasSuffix(".app") {
                    let fullPath = "\(dir)/\(item)"
                    // Skip Apple system apps or MacCare itself by default
                    if item == "Safari.app" || item == "MacCare.app" { continue }
                    if let info = Self.readAppInfo(at: fullPath) {
                        discovered.append(info)
                    }
                }
            }
            return discovered.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        }.value

        self.installedApps = apps
        self.isScanningApps = false
    }

    func pickCustomApp() {
        let panel = NSOpenPanel()
        panel.title = "Choose an Application to Inspect & Uninstall"
        panel.allowedContentTypes = [.applicationBundle]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.directoryURL = URL(fileURLWithPath: "/Applications")

        if panel.runModal() == .OK, let url = panel.url {
            Task {
                let path = url.path
                if let info = await Task.detached(operation: { Self.readAppInfo(at: path) }).value {
                    if !installedApps.contains(where: { $0.appPath == info.appPath }) {
                        installedApps.insert(info, at: 0)
                    }
                    await selectAndScan(app: info)
                }
            }
        }
    }

    func selectAndScan(app: InstalledAppInfo) async {
        scanGeneration &+= 1
        let generation = scanGeneration
        selectedApp = app
        flatAssociatedFiles = []
        associatedFiles = []
        isScanningDetails = true
        statusMessage = nil
        let home = homeDir

        let foundFiles = await Task.detached(priority: .userInitiated) { () -> [AssociatedAppFile] in
            Self.scanAssociatedFiles(for: app, homeDir: home)
        }.value

        guard self.scanGeneration == generation, self.selectedApp?.appPath == app.appPath else {
            return
        }

        self.flatAssociatedFiles = foundFiles
        rebuildGroups()
        isScanningDetails = false
    }

    func toggleFileSelection(path: String) {
        guard let idx = flatAssociatedFiles.firstIndex(where: { $0.path == path }) else { return }
        flatAssociatedFiles[idx].isSelected.toggle()
        rebuildGroups()
    }

    func selectAll(_ select: Bool) {
        for i in flatAssociatedFiles.indices {
            // Always keep the main .app bundle selected unless manually toggled
            flatAssociatedFiles[i].isSelected = select
        }
        rebuildGroups()
    }

    private func rebuildGroups() {
        var groups: [AssociatedAppInfoGroup] = []
        for kind in AssociatedFileKind.allCases {
            let matching = flatAssociatedFiles.filter { $0.kind == kind }
            if !matching.isEmpty {
                groups.append(AssociatedAppInfoGroup(kind: kind, files: matching))
            }
        }
        self.associatedFiles = groups
    }

    var totalSelectedBytes: Int64 {
        flatAssociatedFiles.filter { $0.isSelected }.reduce(0) { $0 + $1.sizeBytes }
    }

    var selectedRequiresAdmin: Bool {
        flatAssociatedFiles.contains { $0.isSelected && $0.requiresAdmin }
    }

    func revealInFinder(_ path: String) {
        let url = URL(fileURLWithPath: path)
        if FileManager.default.fileExists(atPath: path) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            NSWorkspace.shared.open(url.deletingLastPathComponent())
        }
    }

    // MARK: - Perform Clean Uninstall

    func uninstallSelectedFiles() async {
        guard let app = selectedApp else { return }
        let selected = flatAssociatedFiles.filter { $0.isSelected }
        guard !selected.isEmpty else { return }

        isUninstalling = true
        statusMessage = "Stopping running processes and unloading background helpers for \(app.name)..."

        let home = homeDir
        let totalBytes = totalSelectedBytes
        let resultMsg = await Task.detached(priority: .userInitiated) { () -> String in
            let fm = FileManager.default
            let uid = getuid()

            // 1. Gracefully quit running app and boot out embedded helpers only if removing the .app bundle
            let removingAppBundle = selected.contains(where: { $0.kind == .appBundle })
            if removingAppBundle {
                let runningApps = NSWorkspace.shared.runningApplications.filter {
                    $0.bundleIdentifier == app.bundleId ||
                    ($0.bundleURL?.path.hasPrefix(app.appPath) ?? false)
                }
                for rApp in runningApps {
                    rApp.terminate()
                }
                try? await Task.sleep(nanoseconds: 600_000_000)
                for rApp in runningApps where !rApp.isTerminated {
                    rApp.forceTerminate()
                }

                // 1.5. Boot out any embedded LoginItem / Helper bundles inside the .app before removing it
                let embeddedDirs = [
                    "\(app.appPath)/Contents/Library/LoginItems",
                    "\(app.appPath)/Contents/Helpers"
                ]
                for eDir in embeddedDirs {
                    if let entries = try? fm.contentsOfDirectory(atPath: eDir) {
                        for entry in entries where entry.hasSuffix(".app") {
                            let helperPlist = "\(eDir)/\(entry)/Contents/Info.plist"
                            if let dict = NSDictionary(contentsOfFile: helperPlist),
                               let helperBundleId = dict["CFBundleIdentifier"] as? String,
                               !helperBundleId.isEmpty {
                                _ = SystemScanner.runShell("/bin/launchctl", args: ["bootout", "gui/\(uid)/\(helperBundleId)"])
                            }
                        }
                    }
                }
            }

            // 1.6. Remove selected macOS Login Items (and sweep lingering app login items only when removing the app or login item)
            let loginItemsSelected = selected.filter { $0.kind == .loginItem }
            for li in loginItemsSelected {
                if let loginName = li.loginItemName, !loginName.isEmpty {
                    let escapedName = Self.escapeAppleScriptString(loginName)
                    let script = "tell application \"System Events\" to delete (every login item whose name is \"\(escapedName)\")"
                    _ = SystemScanner.runShell("/usr/bin/osascript", args: ["-e", script])
                }
            }
            if removingAppBundle || !loginItemsSelected.isEmpty {
                let escapedAppPath = Self.escapeAppleScriptString(app.appPath)
                let escapedAppName = Self.escapeAppleScriptString(app.name)
                let sweepScript = "tell application \"System Events\" to delete (every login item whose path starts with \"\(escapedAppPath)\" or name is \"\(escapedAppName)\")"
                _ = SystemScanner.runShell("/usr/bin/osascript", args: ["-e", sweepScript])
            }

            // Verify: a login item only counts as removed if it is really gone from System Events
            var failedItems: [String] = []
            var removedLoginItems = 0
            if !loginItemsSelected.isEmpty {
                let remaining = Self.currentLoginItemNames()
                for li in loginItemsSelected {
                    let name = li.loginItemName ?? li.path
                    if let n = li.loginItemName, remaining.contains(n) {
                        failedItems.append("Login Item '\(name)'")
                    } else {
                        removedLoginItems += 1
                    }
                }
            }

            // 2. Unload user LaunchAgents selected for removal
            let userAgents = selected.filter { $0.kind == .launchDaemonOrAgent && !$0.requiresAdmin }
            for agent in userAgents {
                _ = SystemScanner.runShell("/bin/launchctl", args: ["bootout", "gui/\(uid)", agent.path])
                _ = SystemScanner.runShell("/bin/launchctl", args: ["unload", agent.path])
            }

            // 3. Separate user-writable vs admin-required files (excluding virtual loginItem entries)
            var userItems: [AssociatedAppFile] = []
            var adminItems: [AssociatedAppFile] = []

            for item in selected where item.kind != .loginItem {
                if item.requiresAdmin {
                    adminItems.append(item)
                } else {
                    userItems.append(item)
                }
            }

            var movedCount = removedLoginItems
            // Move user-writable items to Trash first, falling back to admin if needed
            for item in userItems {
                guard fm.fileExists(atPath: item.path) else { continue }
                if (try? fm.trashItem(at: URL(fileURLWithPath: item.path), resultingItemURL: nil)) != nil {
                    movedCount += 1
                } else {
                    adminItems.append(item)
                }
            }

            // 4. If any items require administrator privileges (e.g. /Library/LaunchDaemons, /Library/PrivilegedHelperTools, or root-owned .app)
            if !adminItems.isEmpty {
                var shellCommands: [String] = []
                let trashDir = "\(home)/.Trash"
                let timestamp = Int(Date().timeIntervalSince1970)
                // (item, trash destination) pairs so each move can be verified afterwards
                var plannedMoves: [(item: AssociatedAppFile, dest: String)] = []

                for (index, item) in adminItems.enumerated() {
                    let escapedPath = item.path.replacingOccurrences(of: "'", with: "'\\''")
                    if item.kind == .launchDaemonOrAgent {
                        shellCommands.append("/bin/launchctl bootout system '\(escapedPath)' 2>/dev/null || /bin/launchctl unload '\(escapedPath)' 2>/dev/null || true")
                    }
                    // Unique per item: baseName-timestamp-index-shortHash, so same-named files can never collide
                    let baseName = URL(fileURLWithPath: item.path).lastPathComponent
                    let shortHash = SHA256.hash(data: Data(item.path.utf8)).prefix(3).map { String(format: "%02x", $0) }.joined()
                    let dest = "\(trashDir)/\(baseName)-\(timestamp)-\(index)-\(shortHash)"
                    plannedMoves.append((item, dest))
                    let escapedDest = dest.replacingOccurrences(of: "'", with: "'\\''")
                    // mv -n never overwrites an existing destination
                    shellCommands.append("/bin/mv -n '\(escapedPath)' '\(escapedDest)' && /usr/sbin/chown -R \(uid):staff '\(escapedDest)'")
                }

                let combinedCmd = shellCommands.joined(separator: " ; ")
                let result = await TouchIDManager.shared.runPrivilegedCommand(
                    combinedCmd,
                    reason: "Authenticate with Touch ID to unload background daemons and remove privileged files for \(app.name)"
                )
                if result.canceled {
                    return "Canceled uninstallation for \(app.name)."
                }

                // Count only moves that actually happened: source gone and destination present in Trash
                for move in plannedMoves {
                    let sourceGone = !fm.fileExists(atPath: move.item.path)
                    let destExists = fm.fileExists(atPath: move.dest)
                    if sourceGone && destExists {
                        movedCount += 1
                    } else {
                        failedItems.append(URL(fileURLWithPath: move.item.path).lastPathComponent)
                    }
                }
            }

            let formatted = ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)
            if failedItems.isEmpty {
                return "Cleanly removed \(movedCount) items (\(formatted)) for \(app.name) and moved them to your Trash. (Rollback: Restore from Trash anytime before emptying.)"
            } else {
                return "Removed \(movedCount) of \(selected.count) items for \(app.name). Could not remove: \(failedItems.joined(separator: ", ")). (Permission may have been canceled; moved items are in your Trash.)"
            }
        }.value

        isUninstalling = false
        statusMessage = resultMsg
        await loadInstalledApps()
        if let updated = installedApps.first(where: { $0.appPath == app.appPath }) {
            await selectAndScan(app: updated)
        } else {
            selectedApp = nil
            associatedFiles = []
            flatAssociatedFiles = []
        }
    }

    // MARK: - App Discovery & Deep File Scanner

    nonisolated static func currentLoginItemNames() -> Set<String> {
        let raw = SystemScanner.runShell("/usr/bin/osascript", args: ["-e", "tell application \"System Events\" to get the name of every login item"])
        return Set(
            raw.trimmingCharacters(in: .whitespacesAndNewlines)
                .components(separatedBy: ",")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        )
    }

    nonisolated static func readAppInfo(at appPath: String) -> InstalledAppInfo? {
        let plistPath = "\(appPath)/Contents/Info.plist"
        guard let dict = NSDictionary(contentsOfFile: plistPath) else { return nil }
        let bundleId = (dict["CFBundleIdentifier"] as? String) ?? ""
        guard !bundleId.isEmpty else { return nil }

        let fallbackName = URL(fileURLWithPath: appPath).deletingPathExtension().lastPathComponent
        let displayName = (dict["CFBundleDisplayName"] as? String)
            ?? (dict["CFBundleName"] as? String)
            ?? fallbackName
        let version = (dict["CFBundleShortVersionString"] as? String)
            ?? (dict["CFBundleVersion"] as? String)
            ?? "1.0"
        let size = SystemScanner.directorySizeBytes(appPath)

        return InstalledAppInfo(
            name: displayName,
            bundleId: bundleId,
            version: version,
            appPath: appPath,
            appSizeBytes: size
        )
    }

    nonisolated static func escapeAppleScriptString(_ input: String) -> String {
        input
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }

    nonisolated static func matchesAppEntry(
        _ itemName: String,
        appName: String,
        bundleId: String,
        appPath: String
    ) -> Bool {
        let lower = itemName.lowercased()
        let bundleLower = bundleId.lowercased()

        // 1. Strict bundle ID match with segment boundaries (never blindly truncate 4+-component IDs)
        var bundlePrefixes: [String] = []
        if !bundleLower.isEmpty {
            bundlePrefixes.append(bundleLower)
        }
        if bundleLower.contains("cleanmymac") {
            bundlePrefixes.append("com.macpaw.cleanmymac")
        }

        let segmentDelimiters: Set<Character> = [".", "-", "_", " "]
        for prefix in bundlePrefixes where prefix.count >= 6 {
            if lower == prefix { return true }
            for delim in segmentDelimiters where lower.hasPrefix("\(prefix)\(delim)") {
                return true
            }
            // Handle Apple group/TeamID prefixes such as "group.com.vendor.app" or "TEAMID.com.vendor.app"
            if let dotRange = lower.range(of: ".\(prefix)") {
                if dotRange.upperBound == lower.endIndex {
                    return true
                }
                let nextChar = lower[dotRange.upperBound]
                if segmentDelimiters.contains(nextChar) {
                    return true
                }
            }
        }

        // 2. Strict app/folder name match on boundary-delimited basenames, blocking short/generic words
        var entryBase = lower
        for ext in [".binarycookies", ".savedstate", ".webarchive", ".plist", ".crash", ".log", ".bom", ".app", ".ips"] {
            if entryBase.hasSuffix(ext) {
                entryBase = String(entryBase.dropLast(ext.count))
                break
            }
        }

        let genericNames: Set<String> = [
            "code", "notes", "mail", "chat", "maps", "home", "news", "books", "music", "photos",
            "finder", "safari", "clock", "files", "store", "drive", "cloud", "voice", "video",
            "audio", "print", "setup", "helper", "agent", "update", "updater", "install",
            "installer", "system", "apple", "tools", "utils", "player", "viewer", "reader",
            "editor", "studio", "server", "client", "manager"
        ]

        let appFolderName = URL(fileURLWithPath: appPath).deletingPathExtension().lastPathComponent
        let candidates = [
            appName.lowercased(),
            appName.replacingOccurrences(of: " ", with: "").lowercased(),
            appFolderName.lowercased()
        ]

        for candidate in candidates {
            guard candidate.count >= 5, !genericNames.contains(candidate) else { continue }
            if entryBase == candidate { return true }
            for delim in segmentDelimiters where entryBase.hasPrefix("\(candidate)\(delim)") {
                return true
            }
        }

        return false
    }

    nonisolated static func scanAssociatedFiles(for app: InstalledAppInfo, homeDir: String) -> [AssociatedAppFile] {
        var results: [AssociatedAppFile] = []
        var seenPaths = Set<String>()
        let fm = FileManager.default

        func addFile(path: String, kind: AssociatedFileKind) {
            let standardized = URL(fileURLWithPath: path).standardized.path
            guard !seenPaths.contains(standardized), fm.fileExists(atPath: standardized) else { return }
            seenPaths.insert(standardized)

            let size = SystemScanner.directorySizeBytes(standardized)
            let parentDir = URL(fileURLWithPath: standardized).deletingLastPathComponent().path
            let needsAdmin = !fm.isWritableFile(atPath: standardized) || !fm.isWritableFile(atPath: parentDir) || standardized.hasPrefix("/Library/") || standardized.hasPrefix("/private/var/")

            results.append(AssociatedAppFile(
                path: standardized,
                kind: kind,
                sizeBytes: max(size, 4096),
                requiresAdmin: needsAdmin,
                isSelected: true
            ))
        }

        // 1. Always add the main .app bundle
        addFile(path: app.appPath, kind: .appBundle)

        func matchesApp(_ itemName: String) -> Bool {
            Self.matchesAppEntry(itemName, appName: app.name, bundleId: app.bundleId, appPath: app.appPath)
        }

        // 2. Check macOS Login Items via System Events (plus embedded LoginItem helpers)
        let loginScript = """
        tell application "System Events"
            set outLines to ""
            repeat with li in login items
                set liName to name of li
                set liPath to ""
                try
                    set liPath to path of li
                end try
                set outLines to outLines & liName & "|||" & liPath & linefeed
            end repeat
            return outLines
        end tell
        """
        let loginRaw = SystemScanner.runShell("/usr/bin/osascript", args: ["-e", loginScript])
        for line in loginRaw.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let parts = trimmed.components(separatedBy: "|||")
            let liName = parts.first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let liPath = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespacesAndNewlines) : ""
            guard !liName.isEmpty else { continue }

            if matchesApp(liName) || (!liPath.isEmpty && (liPath.hasPrefix(app.appPath) || matchesApp(liPath))) {
                let displayPath = liPath.isEmpty ? "System Events Login Item: \(liName)" : "\(liPath) (Login Item: \(liName))"
                if !seenPaths.contains(displayPath) {
                    seenPaths.insert(displayPath)
                    results.append(AssociatedAppFile(
                        path: displayPath,
                        kind: .loginItem,
                        sizeBytes: 4096,
                        requiresAdmin: false,
                        isSelected: true,
                        loginItemName: liName
                    ))
                }
            }
        }

        let searchLocations: [(String, AssociatedFileKind)] = [
            // Background Agents & Daemons
            ("\(homeDir)/Library/LaunchAgents", .launchDaemonOrAgent),
            ("/Library/LaunchAgents", .launchDaemonOrAgent),
            ("/Library/LaunchDaemons", .launchDaemonOrAgent),

            // Privileged Helpers
            ("/Library/PrivilegedHelperTools", .privilegedHelper),

            // Application Support
            ("\(homeDir)/Library/Application Support", .applicationSupport),
            ("/Library/Application Support", .applicationSupport),
            ("\(homeDir)/Library/Application Support/CrashReporter", .savedStateAndLogs),

            // Sandboxed Containers, Group Containers & Scripts
            ("\(homeDir)/Library/Containers", .container),
            ("\(homeDir)/Library/Group Containers", .container),
            ("\(homeDir)/Library/Application Scripts", .container),
            ("\(homeDir)/Library/Daemon Containers", .container),

            // Caches (including nested crash reporter caches like SentryCrash)
            ("\(homeDir)/Library/Caches", .cache),
            ("\(homeDir)/Library/Caches/SentryCrash", .cache),
            ("\(homeDir)/Library/Caches/com.plausiblelabs.crashreporter.data", .cache),
            ("/Library/Caches", .cache),

            // Preferences
            ("\(homeDir)/Library/Preferences", .preferences),
            ("\(homeDir)/Library/Preferences/ByHost", .preferences),
            ("/Library/Preferences", .preferences),

            // Saved State, Logs, HTTPStorages, WebKit, Cookies
            ("\(homeDir)/Library/Saved Application State", .savedStateAndLogs),
            ("\(homeDir)/Library/Logs", .savedStateAndLogs),
            ("\(homeDir)/Library/Logs/DiagnosticReports", .savedStateAndLogs),
            ("/Library/Logs", .savedStateAndLogs),
            ("\(homeDir)/Library/HTTPStorages", .savedStateAndLogs),
            ("\(homeDir)/Library/WebKit", .savedStateAndLogs),
            ("\(homeDir)/Library/Cookies", .savedStateAndLogs),

            // Installer Receipts
            ("/private/var/db/receipts", .receipt)
        ]

        for (dirPath, kind) in searchLocations {
            guard let entries = try? fm.contentsOfDirectory(atPath: dirPath) else { continue }
            for entry in entries {
                let fullPath = "\(dirPath)/\(entry)"
                if matchesApp(entry) {
                    addFile(path: fullPath, kind: kind)
                } else if kind == .container && dirPath.hasSuffix("/Containers") {
                    // Check UUID-named containers via .com.apple.containermanagerd.metadata.plist
                    let metaPath = "\(fullPath)/.com.apple.containermanagerd.metadata.plist"
                    if let meta = NSDictionary(contentsOfFile: metaPath),
                       let idStr = meta["MCMMetadataIdentifier"] as? String,
                       matchesApp(idStr) {
                        addFile(path: fullPath, kind: kind)
                    }
                }
            }
        }

        return results.sorted { $0.sizeBytes > $1.sizeBytes }
    }
}
