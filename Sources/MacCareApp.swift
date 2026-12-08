import SwiftUI
import AppKit

@main
struct MacCareApp {
    static func main() async {
        if CommandLine.arguments.contains("--background-scan") {
            await SystemScanner.runBackgroundScanAndNotify()
            exit(0)
        } else {
            MacCareGUIApp.main()
        }
    }
}

extension Notification.Name {
    static let macCareOpenHelp = Notification.Name("MacCareOpenHelp")
}

struct MacCareGUIApp: App {
    @StateObject private var sharedScanner = SystemScanner()
    @StateObject private var sharedScreenCleaner = ScreenCleanerManager()
    @AppStorage("com.chip.maccare.menuBarMonitorEnabled") private var menuBarMonitorEnabled: Bool = false

    init() {
        NSApplication.shared.setActivationPolicy(.regular)
        NSApplication.shared.activate(ignoringOtherApps: true)
    }

    var body: some Scene {
        WindowGroup("MacCare — macOS System Health, Cleanup & Security") {
            ContentView(scanner: sharedScanner, screenCleaner: sharedScreenCleaner)
                .frame(minWidth: 940, minHeight: 620)
        }
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(replacing: .help) {
                Button("MacCare Module Guide & Help...") {
                    NotificationCenter.default.post(name: .macCareOpenHelp, object: nil)
                }
                .keyboardShortcut("/", modifiers: [.command, .shift])

                Divider()

                Button("MacCare GitHub Repository...") {
                    if let url = URL(string: "https://github.com/ChipGillespie/MacCare") {
                        NSWorkspace.shared.open(url)
                    }
                }

                Button("Search or Report an Issue on GitHub...") {
                    if let url = URL(string: "https://github.com/ChipGillespie/MacCare/issues") {
                        NSWorkspace.shared.open(url)
                    }
                }
            }
        }

        MenuBarExtra("MacCare", systemImage: "laptopcomputer", isInserted: $menuBarMonitorEnabled) {
            MacCareMenuBarView(scanner: sharedScanner, screenCleaner: sharedScreenCleaner)
        }
        .menuBarExtraStyle(.window)
    }
}

struct MacCareMenuBarView: View {
    @ObservedObject var scanner: SystemScanner
    @ObservedObject var screenCleaner: ScreenCleanerManager

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("MacCare Air Monitor", systemImage: "laptopcomputer")
                    .font(.headline)
                    .foregroundStyle(.teal)
                Spacer()
                if let m = scanner.report?.metrics {
                    Text(m.thermalState)
                        .font(.caption2.bold())
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(m.thermalState == "Nominal" ? Color.green.opacity(0.15) : Color.orange.opacity(0.2))
                        .foregroundStyle(m.thermalState == "Nominal" ? .green : .orange)
                        .clipShape(Capsule())
                }
            }

            Divider()

            if let report = scanner.report {
                let m = report.metrics
                Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
                    GridRow {
                        Text("Strict Free SSD:")
                            .foregroundStyle(.secondary)
                        Text(ByteCountFormatter.string(fromByteCount: m.diskFreeBytes, countStyle: .file))
                            .bold()
                            .foregroundStyle(m.isLowSSDHeadroom ? .orange : .primary)
                    }
                    GridRow {
                        Text("Memory Pressure:")
                            .foregroundStyle(.secondary)
                        Text("\(m.memoryPressureLevel) • Swap: \(String(format: "%.2f", m.memorySwapUsedGB)) GB")
                            .bold()
                            .foregroundStyle(m.memorySwapUsedGB >= 2.0 ? .orange : .primary)
                    }
                    if m.hasBattery {
                        GridRow {
                            Text("Battery:")
                                .foregroundStyle(.secondary)
                            let tempText = m.batteryTemperatureC.map { String(format: " • %.1f°C", $0) } ?? ""
                            Text("\(m.batteryChargePercent)% (\(m.batteryMaxCapacity))\(tempText)")
                                .bold()
                        }
                    }
                    GridRow {
                        Text("Safe Cleanup:")
                            .foregroundStyle(.secondary)
                        Text(ByteCountFormatter.string(fromByteCount: report.totalCleanableBytes, countStyle: .file))
                            .bold()
                            .foregroundStyle(.teal)
                    }
                }
                .font(.caption)
            } else {
                Text("No scan data yet.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Divider()

            HStack(spacing: 8) {
                Button("Refresh") {
                    Task { await scanner.refreshQuickMetrics() }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button("Screen Cleaner") {
                    screenCleaner.startCleaning(durationSeconds: 120)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Spacer()

                Button("Open MacCare") {
                    NSApp.activate(ignoringOtherApps: true)
                    if let window = NSApp.windows.first(where: { $0.canBecomeMain && !($0 is ScreenCleanerWindow) }) {
                        window.makeKeyAndOrderFront(nil)
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(.teal)
                .controlSize(.small)
            }
        }
        .padding(14)
        .frame(width: 300)
    }
}
