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

@MainActor
final class AppRuntimeState {
    static let shared = AppRuntimeState()

    let scanner = SystemScanner()
    let screenCleaner = ScreenCleanerManager()
    let menuBarMonitor: MenuBarMonitorController

    private init() {
        self.menuBarMonitor = MenuBarMonitorController(scanner: scanner, screenCleaner: screenCleaner)
        self.menuBarMonitor.syncWithPreference()
    }
}

/// Pure AppKit opt-in Menu Bar monitor (`NSStatusBar` + `NSPopover`) so SwiftUI's `MenuBarExtra` / `AppGraph`
/// never enters a runloop layout invalidation cycle when background scanner telemetry updates.
@MainActor
final class MenuBarMonitorController: NSObject, NSPopoverDelegate {
    static let preferenceKey = "com.chip.maccare.menuBarMonitorEnabled"

    private let scanner: SystemScanner
    private let screenCleaner: ScreenCleanerManager
    private var statusItem: NSStatusItem?
    private var popover: NSPopover?
    private var defaultsObserver: NSObjectProtocol?

    init(scanner: SystemScanner, screenCleaner: ScreenCleanerManager) {
        self.scanner = scanner
        self.screenCleaner = screenCleaner
        super.init()
        self.defaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: UserDefaults.standard,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.syncWithPreference()
            }
        }
    }

    deinit {
        if let observer = defaultsObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    func syncWithPreference() {
        let enabled = UserDefaults.standard.bool(forKey: Self.preferenceKey)
        setEnabled(enabled)
    }

    func setEnabled(_ enabled: Bool) {
        if enabled {
            guard statusItem == nil else { return }
            let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
            if let button = item.button {
                let image = NSImage(systemSymbolName: "laptopcomputer", accessibilityDescription: "MacCare Air Monitor")
                image?.isTemplate = true
                button.image = image
                button.toolTip = "MacCare Air Monitor"
                button.target = self
                button.action = #selector(togglePopover(_:))
            }
            self.statusItem = item
        } else {
            if let pop = popover {
                pop.performClose(nil)
                pop.contentViewController = nil
                self.popover = nil
            }
            if let item = statusItem {
                NSStatusBar.system.removeStatusItem(item)
                self.statusItem = nil
            }
        }
    }

    @objc private func togglePopover(_ sender: Any?) {
        guard let button = statusItem?.button else { return }
        if let pop = popover, pop.isShown {
            pop.performClose(sender)
            return
        }

        let pop = NSPopover()
        pop.behavior = .transient
        pop.animates = true
        pop.delegate = self

        let hosting = NSHostingController(
            rootView: MacCareMenuBarView(scanner: scanner, screenCleaner: screenCleaner)
        )
        hosting.sizingOptions = .preferredContentSize
        pop.contentViewController = hosting
        self.popover = pop
        pop.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
    }

    func popoverDidClose(_ notification: Notification) {
        popover?.contentViewController = nil
        popover = nil
    }
}

struct MacCareGUIApp: App {
    init() {
        NSApplication.shared.setActivationPolicy(.regular)
        NSApplication.shared.activate(ignoringOtherApps: true)
        _ = AppRuntimeState.shared
    }

    var body: some Scene {
        WindowGroup("MacCare — macOS System Health, Cleanup & Security") {
            ContentView(
                scanner: AppRuntimeState.shared.scanner,
                screenCleaner: AppRuntimeState.shared.screenCleaner
            )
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
