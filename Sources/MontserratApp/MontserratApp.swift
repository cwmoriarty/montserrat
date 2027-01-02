import SwiftUI
import AppKit

final class MontserratAppDelegate: NSObject, NSApplicationDelegate {
    var onOpenSetupWindow: (() -> Void)?
    var onOpenURLs: (([URL]) -> Void)?
    private var queuedURLs: [URL] = []

    func bindHandlers(onOpenSetup: @escaping () -> Void, onOpenURLs: @escaping ([URL]) -> Void) {
        self.onOpenSetupWindow = onOpenSetup
        self.onOpenURLs = onOpenURLs
        if !queuedURLs.isEmpty {
            let pending = queuedURLs
            queuedURLs.removeAll()
            onOpenURLs(pending)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let key = "montserrat.hasCompletedFirstLaunch"
        if !UserDefaults.standard.bool(forKey: key) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                self?.onOpenSetupWindow?()
            }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            onOpenSetupWindow?()
        }
        return true
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        guard !urls.isEmpty else { return }
        if let handler = onOpenURLs {
            handler(urls)
        } else {
            queuedURLs.append(contentsOf: urls)
        }
    }
}

@main
struct MontserratApp: App {
    @NSApplicationDelegateAdaptor(MontserratAppDelegate.self) private var appDelegate
    @StateObject private var model = AppModel()
    @Environment(\.openWindow) private var openWindow

    private var menuBarIcon: String {
        (model.activeMounts.isEmpty && model.containerSessions.isEmpty)
            ? "externaldrive"
            : "externaldrive.fill.badge.checkmark"
    }

    var body: some Scene {
        MenuBarExtra("Montserrat", systemImage: menuBarIcon) {
            DiskMenuView(model: model, onOpenSetup: {
                presentSetupWindow()
            })
            .onAppear {
                bindDelegateHandlers()
            }
        }
        .menuBarExtraStyle(.window)

        Window("Montserrat Setup", id: "welcome") {
            WelcomeSetupView(model: model)
                .onAppear {
                    bindDelegateHandlers()
                }
        }
        .windowResizability(.contentSize)
        .defaultPosition(.center)
    }

    private func bindDelegateHandlers() {
        appDelegate.bindHandlers(
            onOpenSetup: { presentSetupWindow() },
            onOpenURLs: { urls in
                Task { @MainActor in
                    model.handleIncomingFileURLs(urls)
                }
            }
        )
    }

    private func presentSetupWindow() {
        openWindow(id: "welcome")
        NSApplication.shared.activate(ignoringOtherApps: true)
    }
}
