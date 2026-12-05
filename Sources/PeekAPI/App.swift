import SwiftUI
import AppKit
import PeekAPICore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let engine = SpendEngine()
    let launchManager = LaunchAtLoginManager.shared
    private var wakeObserver: NSObjectProtocol?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Run as menu bar accessory without appearing in Dock
        NSApplication.shared.setActivationPolicy(.accessory)
        engine.startPolling()
        launchManager.refreshStatus()

        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.engine.refresh(isWakeup: true)
            }
        }
    }

    deinit {
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
        }
    }
}

private struct MenuBarLabelView: View {
    @ObservedObject var engine: SpendEngine

    var body: some View {
        Text(engine.menuBarTitle)
    }
}

@main
struct PeekAPIApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    init() {
        if LaunchAtLoginManager.handleCommandLineArgs(CommandLine.arguments) {
            exit(0)
        }
    }

    var body: some Scene {
        MenuBarExtra {
            SpendMenuView(engine: appDelegate.engine, launchManager: appDelegate.launchManager)
                .onAppear {
                    appDelegate.launchManager.refreshStatus()
                }
        } label: {
            MenuBarLabelView(engine: appDelegate.engine)
        }
        .menuBarExtraStyle(.window)
    }
}
