import Foundation
import AppKit

@MainActor
final class AppUpdater: ObservableObject {
    @Published var outdatedItems: [UpdatableAppItem] = []
    @Published var upToDateAppsCount: Int = 0
    @Published var macOSUpdateStatus: String = "Not checked yet"
    @Published var pendingMacOSUpdates: [String] = []
    @Published var isChecking: Bool = false
    @Published var isUpdating: Bool = false
    @Published var progressText: String = "Ready"
    @Published var statusMessage: String?

    func checkForUpdates() async {
        guard !isChecking else { return }
        isChecking = true
        statusMessage = nil
        progressText = "Checking Homebrew Casks, CLI Formulae, Sparkle App Feeds, and macOS Updates..."

        let (foundOutdated, upToDateCount, osStatus, pendingOS) = await Task.detached(priority: .userInitiated) { () -> ([UpdatableAppItem], Int, String, [String]) in
            var items: [UpdatableAppItem] = []
            var checkedAppsCount = 0

            // 1. Check Homebrew Outdated JSON (Formulae + Casks with --greedy-auto-updates)
            if FileManager.default.fileExists(atPath: "/opt/homebrew/bin/brew") {
                let jsonOut = Self.runCommandWithStatus("/opt/homebrew/bin/brew", args: ["outdated", "--json=v2", "--greedy-auto-updates"]).stdout
                if let data = jsonOut.data(using: .utf8),
                   let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {

                    // Parse Casks (GUI Apps) first
                    if let casks = root["casks"] as? [[String: Any]] {
                        for c in casks {
                            let token = (c["name"] as? String) ?? ""
                            let installedArr = (c["installed_versions"] as? [String]) ?? []
                            let installed = installedArr.joined(separator: ", ")
                            let current = (c["current_version"] as? String) ?? ""
                            guard !token.isEmpty else { continue }

                            let candidateApp = "/Applications/\(token.capitalized).app"
                            items.append(UpdatableAppItem(
                                name: token,
                                identifier: token,
                                currentVersion: installed,
                                latestVersion: current,
                                source: .homebrewCask,
                                appPath: FileManager.default.fileExists(atPath: candidateApp) ? candidateApp : nil,
                                isSelected: true
                            ))
                        }
                    }

                    // Parse Formulae (CLI tools & libraries)
                    if let formulae = root["formulae"] as? [[String: Any]] {
                        for f in formulae {
                            let name = (f["name"] as? String) ?? ""
                            let installedArr = (f["installed_versions"] as? [String]) ?? []
                            let installed = installedArr.joined(separator: ", ")
                            let current = (f["current_version"] as? String) ?? ""
                            guard !name.isEmpty else { continue }

                            items.append(UpdatableAppItem(
                                name: name,
                                identifier: name,
                                currentVersion: installed,
                                latestVersion: current,
                                source: .homebrewFormula,
                                appPath: nil,
                                isSelected: true
                            ))
                        }
                    }
                }
            }

            // 2. Scan /Applications for Sparkle SUFeedURL apps
            if let appEntries = try? FileManager.default.contentsOfDirectory(atPath: "/Applications") {
                for entry in appEntries where entry.hasSuffix(".app") {
                    let fullPath = "/Applications/\(entry)"
                    let plistPath = "\(fullPath)/Contents/Info.plist"
                    guard let dict = NSDictionary(contentsOfFile: plistPath) else { continue }
                    checkedAppsCount += 1

                    guard let feedURLStr = dict["SUFeedURL"] as? String,
                          let feedURL = URL(string: feedURLStr) else { continue }

                    let appName = (dict["CFBundleDisplayName"] as? String)
                        ?? (dict["CFBundleName"] as? String)
                        ?? entry.replacingOccurrences(of: ".app", with: "")
                    let bundleId = (dict["CFBundleIdentifier"] as? String) ?? entry
                    let shortVer = (dict["CFBundleShortVersionString"] as? String) ?? ""
                    let buildVer = (dict["CFBundleVersion"] as? String) ?? ""
                    let effectiveCurrent = shortVer.isEmpty ? buildVer : shortVer

                    // Skip if already listed via Homebrew Cask
                    if items.contains(where: { $0.name.localizedCaseInsensitiveCompare(appName) == .orderedSame }) {
                        continue
                    }

                    if let latestSparkle = Self.fetchLatestSparkleVersion(from: feedURL),
                       !latestSparkle.isEmpty,
                       latestSparkle != shortVer,
                       latestSparkle != buildVer,
                       Self.isVersionNewer(latestSparkle, than: effectiveCurrent) {
                        items.append(UpdatableAppItem(
                            name: appName,
                            identifier: bundleId,
                            currentVersion: effectiveCurrent,
                            latestVersion: latestSparkle,
                            source: .sparkleFeed,
                            appPath: fullPath,
                            isSelected: false
                        ))
                    }
                }
            }

            // 3. Real macOS Software Update check (reads cached RecommendedUpdates without slow/blocking UI prompts)
            let osCheck = Self.checkMacOSUpdates()

            return (items, checkedAppsCount, osCheck.status, osCheck.pending)
        }.value

        self.outdatedItems = foundOutdated
        self.upToDateAppsCount = upToDateCount
        self.macOSUpdateStatus = osStatus
        self.pendingMacOSUpdates = pendingOS
        self.isChecking = false
        self.progressText = "Found \(foundOutdated.count) available updates across your installed apps & packages."
    }

    func openSoftwareUpdateSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Software-Update-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }

    nonisolated static func checkMacOSUpdates() -> (status: String, pending: [String]) {
        let suPlistPath = "/Library/Preferences/com.apple.SoftwareUpdate.plist"
        guard let dict = NSDictionary(contentsOfFile: suPlistPath) else {
            return ("Check in System Settings → Software Update", [])
        }

        var pending: [String] = []
        if let recommended = dict["RecommendedUpdates"] as? [[String: Any]] {
            for rec in recommended {
                let name = (rec["Display Name"] as? String) ?? (rec["Product Key"] as? String) ?? "macOS Update"
                let ver = (rec["Display Version"] as? String) ?? ""
                pending.append(ver.isEmpty ? name : "\(name) \(ver)")
            }
        }

        var lastCheckNote = ""
        if let lastDate = dict["LastSuccessfulDate"] as? Date {
            lastCheckNote = " (Last checked \(lastDate.formatted(date: .abbreviated, time: .shortened)))"
        }

        if pending.isEmpty {
            return ("macOS & XProtect appear up to date\(lastCheckNote)", [])
        } else {
            return ("Pending macOS Update(s): \(pending.joined(separator: ", "))\(lastCheckNote)", pending)
        }
    }

    nonisolated private static func fetchLatestSparkleVersion(from url: URL) -> String? {
        var request = URLRequest(url: url, timeoutInterval: 2.5)
        request.httpMethod = "GET"
        let sem = DispatchSemaphore(value: 0)
        var xmlString: String?

        let task = URLSession.shared.dataTask(with: request) { data, resp, _ in
            if let http = resp as? HTTPURLResponse,
               (200...299).contains(http.statusCode),
               let d = data {
                xmlString = String(data: d, encoding: .utf8)
            }
            sem.signal()
        }
        task.resume()
        _ = sem.wait(timeout: .now() + 3.0)

        guard let xml = xmlString else { return nil }
        return parseHighestSparkleVersion(from: xml)
    }

    nonisolated static func parseHighestSparkleVersion(from xml: String) -> String? {
        var candidates: [String] = []

        // 1. Scan all sparkle:shortVersionString="..." attributes
        var searchStart = xml.startIndex
        while let attrRange = xml.range(of: "sparkle:shortVersionString=\"", range: searchStart..<xml.endIndex) {
            let after = xml[attrRange.upperBound...]
            if let endQuote = after.firstIndex(of: "\"") {
                let val = String(after[..<endQuote]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !val.isEmpty {
                    candidates.append(val)
                }
                searchStart = xml.index(after: endQuote)
            } else {
                break
            }
        }

        // 2. Scan all <sparkle:shortVersionString>...</sparkle:shortVersionString> elements safely
        var tagStart = xml.startIndex
        while let openRange = xml.range(of: "<sparkle:shortVersionString>", range: tagStart..<xml.endIndex) {
            guard let closeRange = xml.range(of: "</sparkle:shortVersionString>", range: openRange.upperBound..<xml.endIndex) else {
                break
            }
            let val = String(xml[openRange.upperBound..<closeRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !val.isEmpty {
                candidates.append(val)
            }
            tagStart = closeRange.upperBound
        }

        guard !candidates.isEmpty else { return nil }
        var best = candidates[0]
        for candidate in candidates.dropFirst() {
            if isVersionNewer(candidate, than: best) {
                best = candidate
            }
        }
        return best
    }

    nonisolated static func isVersionNewer(_ candidate: String, than installed: String) -> Bool {
        let candTrimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        let instTrimmed = installed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !candTrimmed.isEmpty else { return false }
        guard !instTrimmed.isEmpty else { return false }

        let candParts = candTrimmed.split(separator: "-", maxSplits: 1).map(String.init)
        let instParts = instTrimmed.split(separator: "-", maxSplits: 1).map(String.init)
        let candBase = candParts[0]
        let instBase = instParts[0]

        let baseOrder = candBase.compare(instBase, options: .numeric)
        if baseOrder != .orderedSame {
            return baseOrder == .orderedDescending
        }

        // Same base numeric version (e.g., 2.0.0 vs 2.0.0-beta.1): stable beats prerelease
        let candPre = candParts.count > 1 ? candParts[1] : nil
        let instPre = instParts.count > 1 ? instParts[1] : nil
        switch (candPre, instPre) {
        case (nil, .some): return true
        case (.some, nil): return false
        case (nil, nil): return false
        case let (.some(cp), .some(ip)):
            return cp.compare(ip, options: .numeric) == .orderedDescending
        }
    }

    func toggleSelection(_ id: String) {
        guard let idx = outdatedItems.firstIndex(where: { $0.id == id }) else { return }
        outdatedItems[idx].isSelected.toggle()
    }

    func selectAll(_ select: Bool) {
        for i in outdatedItems.indices {
            if outdatedItems[i].source != .sparkleFeed {
                outdatedItems[i].isSelected = select
            }
        }
    }

    func updateSingleItem(_ item: UpdatableAppItem) async {
        if item.source == .sparkleFeed, let appPath = item.appPath {
            NSWorkspace.shared.open(URL(fileURLWithPath: appPath))
            statusMessage = "Opened \(item.name) so you can use its built-in 'Check for Updates...' menu item."
            return
        }
        await runBrewUpgrade(items: [item])
    }

    func updateSelectedItems() async {
        let targets = outdatedItems.filter { $0.isSelected && $0.source != .sparkleFeed }
        guard !targets.isEmpty else { return }
        await runBrewUpgrade(items: targets)
    }

    private func runBrewUpgrade(items: [UpdatableAppItem]) async {
        guard !isUpdating else { return }
        isUpdating = true
        statusMessage = nil

        var updatedNames: [String] = []
        var failedNames: [String] = []
        for item in items {
            progressText = "Updating \(item.name) (\(item.currentVersion) → \(item.latestVersion))..."
            let isCask = (item.source == .homebrewCask)
            let id = item.identifier
            let res = await Task.detached(priority: .userInitiated) { () -> (Int32, String) in
                let args = isCask ? ["upgrade", "--cask", id] : ["upgrade", id]
                return Self.runCommandWithStatus("/opt/homebrew/bin/brew", args: args)
            }.value
            if res.0 == 0 {
                updatedNames.append(item.name)
            } else {
                failedNames.append(item.name)
            }
        }

        isUpdating = false
        await checkForUpdates()
        if failedNames.isEmpty {
            statusMessage = "Updated \(updatedNames.count) item(s): \(updatedNames.joined(separator: ", "))."
        } else if updatedNames.isEmpty {
            statusMessage = "Failed to update: \(failedNames.joined(separator: ", ")). Check Homebrew permissions or close running apps."
        } else {
            statusMessage = "Updated \(updatedNames.count) item(s) (\(updatedNames.joined(separator: ", "))); failed: \(failedNames.joined(separator: ", "))."
        }
    }

    nonisolated private static func runCommandWithStatus(_ executable: String, args: [String]) -> (exitCode: Int32, stdout: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = args
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return (process.terminationStatus, String(data: data, encoding: .utf8) ?? "")
        } catch {
            return (-1, "")
        }
    }
}
