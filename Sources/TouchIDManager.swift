import Foundation
import LocalAuthentication
import AppKit

public struct PrivilegedCommandResult {
    public let output: String
    public let success: Bool
    public let canceled: Bool

    public init(output: String, success: Bool, canceled: Bool) {
        self.output = output
        self.success = success
        self.canceled = canceled
    }
}

public enum SudoTouchIDStatus: String, Codable {
    case enabled = "Configured & Active"
    case disabled = "Disabled in sudo_local"
    case notConfigured = "Not Configured"
}

@MainActor
public final class TouchIDManager: ObservableObject {
    public static let shared = TouchIDManager()

    public static let userDefaultsKeyEnableTouchID = "com.chip.maccare.enableTouchIDForPrivilege"

    @Published public private(set) var isHardwareAvailable: Bool = false
    @Published public private(set) var isEnrolled: Bool = false
    @Published public private(set) var biometryType: LABiometryType = .none
    @Published public private(set) var sudoStatus: SudoTouchIDStatus = .notConfigured
    @Published public private(set) var isConfiguringSudo: Bool = false
    @Published public var isTouchIDEnabled: Bool {
        didSet {
            UserDefaults.standard.set(isTouchIDEnabled, forKey: Self.userDefaultsKeyEnableTouchID)
        }
    }

    private var appActiveObserver: NSObjectProtocol?

    public init() {
        let storedPref = UserDefaults.standard.object(forKey: Self.userDefaultsKeyEnableTouchID) as? Bool
        // Default to enabled if Touch ID is available
        self.isTouchIDEnabled = storedPref ?? true
        refreshStatus()

        appActiveObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.refreshStatus()
            }
        }
    }

    public func refreshStatus() {
        let context = LAContext()
        var error: NSError?
        let canBio = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error)

        self.biometryType = context.biometryType
        self.isHardwareAvailable = (context.biometryType == .touchID) || canBio || (error?.code == LAError.biometryNotEnrolled.rawValue)
        self.isEnrolled = canBio
        self.sudoStatus = Self.getSudoTouchIDStatus()
    }

    // MARK: - Static Diagnostic Helpers

    nonisolated public static func checkHardwareAvailable() -> Bool {
        let context = LAContext()
        var error: NSError?
        let canBio = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error)
        if canBio || context.biometryType == .touchID {
            return true
        }
        if let error = error, error.code == LAError.biometryNotEnrolled.rawValue {
            return true
        }
        return false
    }

    nonisolated public static func checkBiometricsEnrolled() -> Bool {
        let context = LAContext()
        var error: NSError?
        return context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error)
    }

    nonisolated public static func parseSudoLocal(content: String?) -> SudoTouchIDStatus {
        guard let content = content else { return .notConfigured }
        var hasCommented = false
        for line in content.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("#") && trimmed.contains("pam_tid.so") {
                hasCommented = true
            } else if !trimmed.hasPrefix("#") && trimmed.contains("pam_tid.so") {
                return .enabled
            }
        }
        return hasCommented ? .disabled : .notConfigured
    }

    nonisolated public static func getSudoTouchIDStatus(path: String = "/etc/pam.d/sudo_local") -> SudoTouchIDStatus {
        guard FileManager.default.fileExists(atPath: path),
              let content = try? String(contentsOfFile: path, encoding: .utf8) else {
            return .notConfigured
        }
        return parseSudoLocal(content: content)
    }

    public var statusDescription: String {
        if !isHardwareAvailable {
            return "Touch ID sensor not detected on this Mac"
        }
        if !isEnrolled {
            return "Touch ID hardware detected, but no fingerprints are enrolled in System Settings"
        }
        if !isTouchIDEnabled {
            return "Touch ID available but disabled in MacCare settings"
        }
        if sudoStatus == .enabled {
            return "Touch ID active for privileged tasks (passwordless via PAM)"
        }
        return "Enable 'Touch ID for Sudo' below for fingerprint-only elevation"
    }

    // MARK: - AppleScript Formatting & Error Parsing

    /// Escapes a shell command and optional prompt reason into a valid `do shell script` AppleScript source string.
    nonisolated public static func buildAdminAppleScript(command: String, prompt: String?) -> String {
        let escapedCmd = command
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")

        if let prompt = prompt?.trimmingCharacters(in: .whitespacesAndNewlines), !prompt.isEmpty {
            let escapedPrompt = prompt
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
            return "do shell script \"\(escapedCmd)\" with prompt \"\(escapedPrompt)\" with administrator privileges"
        } else {
            return "do shell script \"\(escapedCmd)\" with administrator privileges"
        }
    }

    /// Parses an `NSAppleScript` error dictionary into a `PrivilegedCommandResult`.
    nonisolated public static func parseAppleScriptError(_ errorDict: NSDictionary) -> PrivilegedCommandResult {
        let errorNum = (errorDict[NSAppleScript.errorNumber] as? Int) ?? -1
        let errorMsg = (errorDict[NSAppleScript.errorMessage] as? String)
            ?? (errorDict[NSAppleScript.errorBriefMessage] as? String)
            ?? "Privileged command failed (error \(errorNum))."

        if errorNum == -128 || errorMsg.lowercased().contains("user canceled") {
            return PrivilegedCommandResult(output: "Canceled by user.", success: false, canceled: true)
        }
        return PrivilegedCommandResult(output: errorMsg, success: false, canceled: false)
    }

    // MARK: - Biometric Authentication

    /// Prompts the user with the native macOS Touch ID biometric sheet for in-app verification.
    public func authenticate(reason: String) async -> (success: Bool, canceled: Bool, errorDescription: String?) {
        let context = LAContext()
        context.localizedCancelTitle = "Cancel"

        let policy: LAPolicy = .deviceOwnerAuthentication

        var authError: NSError?
        guard context.canEvaluatePolicy(policy, error: &authError) else {
            return (false, false, authError?.localizedDescription ?? "Authentication policy unavailable")
        }

        do {
            let success = try await context.evaluatePolicy(policy, localizedReason: reason)
            return (success, false, nil)
        } catch let err as LAError {
            switch err.code {
            case .userCancel, .appCancel, .systemCancel:
                return (false, true, "Canceled by user")
            default:
                return (false, false, err.localizedDescription)
            }
        } catch {
            return (false, false, error.localizedDescription)
        }
    }

    // MARK: - Privileged Execution

    /// Executes an AppleScript `do shell script ... with administrator privileges` on the caller's thread
    /// so `SecurityAgent` prompts without freezing `@MainActor`.
    nonisolated private static func runAppleScriptBlocking(command: String, reason: String) -> PrivilegedCommandResult {
        let source = buildAdminAppleScript(command: command, prompt: reason)
        guard let script = NSAppleScript(source: source) else {
            return PrivilegedCommandResult(output: "Failed to initialize NSAppleScript.", success: false, canceled: false)
        }
        var errorDict: NSDictionary?
        let descriptor = script.executeAndReturnError(&errorDict)
        if let errorDict = errorDict {
            return parseAppleScriptError(errorDict)
        }
        return PrivilegedCommandResult(output: descriptor.stringValue ?? "", success: true, canceled: false)
    }

    /// Executes an AppleScript `do shell script ... with administrator privileges` in-process via `NSAppleScript`
    /// so macOS attributes the authorization request directly to the signed `MacCare.app` bundle.
    public func executeAppleScriptInProcess(command: String, reason: String) -> PrivilegedCommandResult {
        Self.runAppleScriptBlocking(command: command, reason: reason)
    }

    /// Determines whether a non-zero `sudo -S` invocation failed to authenticate (rather than the target command failing)
    /// and should seamlessly fall back to the `NSAppleScript` administrator dialog.
    nonisolated public static func shouldFallbackToAppleScript(sudoExitCode: Int32, sudoOutput: String) -> Bool {
        guard sudoExitCode != 0 else { return false }
        let lower = sudoOutput.lowercased()
        let authFailureMarkers = [
            "password is required",
            "no tty present",
            "no askpass",
            "sorry, try again",
            "incorrect password attempt",
            "unable to authenticate",
            "authentication failure",
            "not in the sudoers"
        ]
        return authFailureMarkers.contains(where: { lower.contains($0) })
    }

    /// Runs a root command via `/usr/bin/sudo` when `/etc/pam.d/sudo_local` (`pam_tid.so`) is active,
    /// allowing single-prompt Touch ID fingerprint elevation with zero password entry.
    nonisolated private static func executeViaSudoTouchID(command: String) -> (exitCode: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
        process.arguments = ["-S", "-p", "", "/bin/sh", "-c", command]
        process.standardInput = FileHandle.nullDevice
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do {
            try process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            let output = String(data: data, encoding: .utf8) ?? ""
            return (process.terminationStatus, output)
        } catch {
            return (-1, error.localizedDescription)
        }
    }

    /// Centralized runner for privileged system commands without double-prompting or blocking the main thread:
    /// - When Touch ID is enabled and `/etc/pam.d/sudo_local` (`pam_tid.so`) is configured, tries `sudo` first
    ///   so macOS prompts once with Touch ID and executes immediately as root.
    /// - If `sudo` cannot authenticate non-interactively (e.g., clamshell mode or "Use Password..."), or if
    ///   Touch ID isn't configured, runs `NSAppleScript` off the main actor via `Task.detached`.
    public func runPrivilegedCommand(_ command: String, reason: String) async -> PrivilegedCommandResult {
        refreshStatus()

        if isHardwareAvailable && isEnrolled && isTouchIDEnabled && sudoStatus == .enabled {
            let sudoRes = await Task.detached(priority: .userInitiated) {
                Self.executeViaSudoTouchID(command: command)
            }.value

            if sudoRes.exitCode == 0 {
                return PrivilegedCommandResult(output: sudoRes.output, success: true, canceled: false)
            }

            if !Self.shouldFallbackToAppleScript(sudoExitCode: sudoRes.exitCode, sudoOutput: sudoRes.output) {
                return PrivilegedCommandResult(output: sudoRes.output, success: false, canceled: false)
            }
            // Fall through to NSAppleScript password/Touch ID prompt off the main thread
        }

        return await Task.detached(priority: .userInitiated) {
            Self.runAppleScriptBlocking(command: command, reason: reason)
        }.value
    }

    // MARK: - Sudo PAM Configuration Helpers

    /// Generates a self-cleaning `.command` script to configure or remove `/etc/pam.d/sudo_local`
    /// inside an interactive Terminal session (required by macOS `kTCCServiceSystemPolicySysAdminFiles`).
    nonisolated public static func buildSudoPamTerminalScript(enable: Bool) -> String {
        if enable {
            return """
            #!/bin/sh
            trap '/bin/rm -f "$0"' EXIT INT TERM HUP
            clear
            echo "========================================================"
            echo "  MacCare — Enable Touch ID for Sudo"
            echo "========================================================"
            echo ""
            echo "macOS protects /etc/pam.d/sudo_local with System Admin"
            echo "Files security, requiring an interactive Terminal session."
            echo ""
            echo "Enter your Mac password below (and click 'Allow' if macOS"
            echo "asks to let Terminal administer your computer):"
            echo ""
            if /usr/bin/sudo /bin/sh -c 'if [ -f /etc/pam.d/sudo_local.template ]; then /usr/bin/sed "s/^#auth/auth/" /etc/pam.d/sudo_local.template > /etc/pam.d/sudo_local; else echo "auth       sufficient     pam_tid.so" > /etc/pam.d/sudo_local; fi && /bin/chmod 444 /etc/pam.d/sudo_local && /usr/sbin/chown root:wheel /etc/pam.d/sudo_local'; then
                echo ""
                echo "Touch ID is now enabled for sudo and MacCare!"
                sleep 1
                /usr/bin/open -a MacCare 2>/dev/null || true
                exit 0
            else
                echo ""
                echo "Could not update /etc/pam.d/sudo_local."
                sleep 2
                exit 1
            fi
            """
        } else {
            return """
            #!/bin/sh
            trap '/bin/rm -f "$0"' EXIT INT TERM HUP
            clear
            echo "========================================================"
            echo "  MacCare — Revert Sudo to Standard Password"
            echo "========================================================"
            echo ""
            echo "Confirm with Touch ID or your password to remove /etc/pam.d/sudo_local:"
            echo ""
            if /usr/bin/sudo /bin/rm -f /etc/pam.d/sudo_local; then
                echo ""
                echo "Removed /etc/pam.d/sudo_local."
                sleep 1
                /usr/bin/open -a MacCare 2>/dev/null || true
                exit 0
            else
                echo ""
                echo "Could not remove /etc/pam.d/sudo_local."
                sleep 2
                exit 1
            fi
            """
        }
    }

    /// Launches a `.command` script in Terminal.app and polls `/etc/pam.d/sudo_local` until verified on disk.
    private func runTerminalSudoPamHelper(enable: Bool) async -> (success: Bool, message: String) {
        let fm = FileManager.default
        let scriptPath = "/tmp/maccare-sudo-touchid-\(UUID().uuidString.prefix(8)).command"
        let content = Self.buildSudoPamTerminalScript(enable: enable)

        do {
            try content.write(toFile: scriptPath, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: scriptPath)
        } catch {
            return (false, "Could not prepare Terminal helper script: \(error.localizedDescription)")
        }

        isConfiguringSudo = true
        defer {
            isConfiguringSudo = false
            try? fm.removeItem(atPath: scriptPath)
            refreshStatus()
        }

        let opened = NSWorkspace.shared.open(URL(fileURLWithPath: scriptPath))
        guard opened else {
            return (false, "Could not launch Terminal.app to update /etc/pam.d/sudo_local.")
        }

        // Poll up to 90 seconds for the user to complete authentication in Terminal
        for tick in 0..<180 {
            try? await Task.sleep(nanoseconds: 500_000_000)
            let current = Self.getSudoTouchIDStatus()
            if enable && current == .enabled {
                refreshStatus()
                return (true, "Touch ID for sudo is now Configured & Active in /etc/pam.d/sudo_local.")
            }
            if !enable && current != .enabled {
                refreshStatus()
                return (true, "Removed /etc/pam.d/sudo_local. Sudo reverted to standard password.")
            }
            // Once the script removes itself via its EXIT trap (after initial launch grace period), stop waiting
            if tick >= 4 && !fm.fileExists(atPath: scriptPath) {
                try? await Task.sleep(nanoseconds: 300_000_000)
                refreshStatus()
                if enable && sudoStatus == .enabled {
                    return (true, "Touch ID for sudo is now Configured & Active in /etc/pam.d/sudo_local.")
                }
                if !enable && sudoStatus != .enabled {
                    return (true, "Removed /etc/pam.d/sudo_local. Sudo reverted to standard password.")
                }
                return (false, "Sudo Touch ID update was not completed in Terminal.")
            }
        }

        refreshStatus()
        if enable && sudoStatus == .enabled {
            return (true, "Touch ID for sudo is now Configured & Active in /etc/pam.d/sudo_local.")
        }
        return (false, "Timed out waiting for Terminal confirmation. Status will refresh automatically once completed.")
    }

    /// Enables Touch ID for sudo by creating `/etc/pam.d/sudo_local` with `auth sufficient pam_tid.so`
    /// and verifying on disk that the status is `.enabled`.
    public func enableSudoTouchID() async -> (success: Bool, message: String) {
        refreshStatus()
        if sudoStatus == .enabled {
            return (true, "Touch ID for sudo is already Configured & Active.")
        }
        return await runTerminalSudoPamHelper(enable: true)
    }

    /// Disables Touch ID for sudo by removing `/etc/pam.d/sudo_local` and verifying on disk.
    public func disableSudoTouchID() async -> (success: Bool, message: String) {
        refreshStatus()
        if sudoStatus != .enabled {
            return (true, "Touch ID for sudo is already disabled.")
        }
        // Try direct sudo first; if blocked by System Admin Files TCC, fall back to interactive Terminal helper
        let direct = await Task.detached(priority: .userInitiated) {
            Self.executeViaSudoTouchID(command: "/bin/rm -f /etc/pam.d/sudo_local")
        }.value
        refreshStatus()
        if direct.exitCode == 0 && sudoStatus != .enabled {
            return (true, "Removed /etc/pam.d/sudo_local. Terminal sudo reverted to standard password.")
        }
        return await runTerminalSudoPamHelper(enable: false)
    }
}
