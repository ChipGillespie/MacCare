import Foundation
import LocalAuthentication

@main
enum TouchIDManagerTests {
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
        print("Running TouchIDManagerTests...")

        // 1. Test PAM parsing with nil / non-existent content
        print("• Sudo PAM parsing: nil / empty")
        expect(TouchIDManager.parseSudoLocal(content: nil) == .notConfigured, "nil content should be .notConfigured")
        expect(TouchIDManager.parseSudoLocal(content: "") == .notConfigured, "empty content should be .notConfigured")

        // 2. Test PAM parsing with template / commented pam_tid
        print("• Sudo PAM parsing: commented pam_tid")
        let commentedTemplate = """
        # sudo_local: local config file which survives system update
        #auth       sufficient     pam_tid.so
        """
        expect(TouchIDManager.parseSudoLocal(content: commentedTemplate) == .disabled, "commented pam_tid should be .disabled")

        // 3. Test PAM parsing with active pam_tid
        print("• Sudo PAM parsing: active pam_tid")
        let activeConfig = """
        # sudo_local: local config file which survives system update
        auth       sufficient     pam_tid.so
        """
        expect(TouchIDManager.parseSudoLocal(content: activeConfig) == .enabled, "active pam_tid should be .enabled")

        // 4. Test PAM parsing with multiple lines and tabs/spaces
        print("• Sudo PAM parsing: active with trailing spaces and other directives")
        let multiConfig = """
        # Custom PAM configuration
        auth       optional       pam_permit.so
        auth       sufficient     pam_tid.so   
        account    required       pam_permit.so
        """
        expect(TouchIDManager.parseSudoLocal(content: multiConfig) == .enabled, "active pam_tid in multi-line config should be .enabled")

        // 5. Test temporary file getSudoTouchIDStatus
        print("• Sudo PAM file status via getSudoTouchIDStatus")
        let tmpDir = FileManager.default.temporaryDirectory
        let tmpFile = tmpDir.appendingPathComponent("sudo_local_test_\(UUID().uuidString)")
        try? activeConfig.write(to: tmpFile, atomically: true, encoding: .utf8)
        expect(TouchIDManager.getSudoTouchIDStatus(path: tmpFile.path) == .enabled, "temporary file status should be .enabled")
        try? FileManager.default.removeItem(at: tmpFile)
        expect(TouchIDManager.getSudoTouchIDStatus(path: tmpFile.path) == .notConfigured, "missing file status should be .notConfigured")

        // 6. Test hardware check invariants (portable across Macs with/without Touch ID and sandboxes)
        print("• Hardware and biometrics detection invariants")
        let hardware = TouchIDManager.checkHardwareAvailable()
        let enrolled = TouchIDManager.checkBiometricsEnrolled()
        if enrolled {
            expect(hardware == true, "if biometrics are enrolled, hardware must be reported available")
        }

        // 7. Test AppleScript source generation & escaping for NSAppleScript
        print("• NSAppleScript source formatting and escaping")
        let simpleScript = TouchIDManager.buildAdminAppleScript(command: "/bin/rm -f '/tmp/a'", prompt: "Remove temp file")
        expect(
            simpleScript == "do shell script \"/bin/rm -f '/tmp/a'\" with prompt \"Remove temp file\" with administrator privileges",
            "simple script with prompt should match expected syntax"
        )

        let quotedScript = TouchIDManager.buildAdminAppleScript(command: "echo \"hello\\world\"", prompt: "Confirm \"test\"")
        expect(
            quotedScript == "do shell script \"echo \\\"hello\\\\world\\\"\" with prompt \"Confirm \\\"test\\\"\" with administrator privileges",
            "quotes and backslashes should be escaped cleanly"
        )

        let noPromptScript = TouchIDManager.buildAdminAppleScript(command: "true", prompt: "   ")
        expect(
            noPromptScript == "do shell script \"true\" with administrator privileges",
            "blank prompt should omit with prompt clause"
        )

        // 8. Test NSAppleScript error dictionary parsing
        print("• NSAppleScript error parsing")
        let cancelDict: NSDictionary = [
            NSAppleScript.errorNumber: -128,
            NSAppleScript.errorMessage: "User canceled."
        ]
        let parsedCancel = TouchIDManager.parseAppleScriptError(cancelDict)
        expect(parsedCancel.success == false, "cancel should not succeed")
        expect(parsedCancel.canceled == true, "error -128 should mark canceled = true")

        let failDict: NSDictionary = [
            NSAppleScript.errorNumber: 1,
            NSAppleScript.errorMessage: "rm: /protected: Operation not permitted"
        ]
        let parsedFail = TouchIDManager.parseAppleScriptError(failDict)
        expect(parsedFail.success == false, "failure should mark success = false")
        expect(parsedFail.canceled == false, "error 1 should not mark canceled = true")
        expect(parsedFail.output.contains("Operation not permitted"), "error message should be preserved")

        // 9. Test sudo_local Terminal helper script generation
        print("• Sudo PAM Terminal helper script generation")
        let enableScript = TouchIDManager.buildSudoPamTerminalScript(enable: true)
        expect(enableScript.hasPrefix("#!/bin/sh"), "enable script should start with #!/bin/sh")
        expect(enableScript.contains("trap '/bin/rm -f \"$0\"' EXIT"), "enable script should self-clean via EXIT trap")
        expect(enableScript.contains("pam_tid.so"), "enable script should configure pam_tid.so")
        expect(enableScript.contains("/bin/chmod 444 /etc/pam.d/sudo_local"), "enable script should enforce 0444 permissions")

        let disableScript = TouchIDManager.buildSudoPamTerminalScript(enable: false)
        expect(disableScript.hasPrefix("#!/bin/sh"), "disable script should start with #!/bin/sh")
        expect(disableScript.contains("/bin/rm -f /etc/pam.d/sudo_local"), "disable script should remove sudo_local")

        // 10. Test PrivilegedCommandResult struct properties
        print("• PrivilegedCommandResult initialization")
        let resSuccess = PrivilegedCommandResult(output: "Done", success: true, canceled: false)
        expect(resSuccess.success == true, "success should be true")
        expect(resSuccess.canceled == false, "canceled should be false")
        expect(resSuccess.output == "Done", "output should match")

        let resCancel = PrivilegedCommandResult(output: "Canceled", success: false, canceled: true)
        expect(resCancel.success == false, "success should be false")
        expect(resCancel.canceled == true, "canceled should be true")

        // 11. Test sudo -> AppleScript fallback classification
        print("• Sudo authentication fallback detection")
        expect(
            TouchIDManager.shouldFallbackToAppleScript(sudoExitCode: 0, sudoOutput: "password is required") == false,
            "exit code 0 should never fall back to AppleScript"
        )
        expect(
            TouchIDManager.shouldFallbackToAppleScript(sudoExitCode: 1, sudoOutput: "sudo: a password is required") == true,
            "sudo password required should fall back to AppleScript"
        )
        expect(
            TouchIDManager.shouldFallbackToAppleScript(sudoExitCode: 1, sudoOutput: "sudo: no tty present and no askpass program specified") == true,
            "no tty/askpass should fall back to AppleScript"
        )
        expect(
            TouchIDManager.shouldFallbackToAppleScript(sudoExitCode: 1, sudoOutput: "Sorry, try again.") == true,
            "sudo retry message should fall back to AppleScript"
        )
        expect(
            TouchIDManager.shouldFallbackToAppleScript(sudoExitCode: 1, sudoOutput: "tmutil: Operation not permitted") == false,
            "target command error after auth should not trigger AppleScript fallback"
        )

        print("\n\(checks - failures)/\(checks) checks passed")
        if failures > 0 {
            exit(1)
        }
    }
}
