import SwiftUI
import AppKit

final class MontserratAppDelegate: NSObject, NSApplicationDelegate {
    var onOpenSetupWindow: (() -> Void)?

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
}

@main
struct MontserratApp: App {
    @NSApplicationDelegateAdaptor(MontserratAppDelegate.self) private var appDelegate
    @StateObject private var model = AppModel()
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        MenuBarExtra("Montserrat", systemImage: "externaldrive.badge.checkmark") {
            DiskMenuView(model: model, onOpenSetup: {
                presentSetupWindow()
            })
            .onAppear {
                appDelegate.onOpenSetupWindow = {
                    presentSetupWindow()
                }
            }
        }
        .menuBarExtraStyle(.window)

        Window("Montserrat Setup", id: "welcome") {
            WelcomeSetupView(model: model)
                .onAppear {
                    appDelegate.onOpenSetupWindow = {
                        presentSetupWindow()
                    }
                }
        }
        .windowResizability(.contentSize)
        .defaultPosition(.center)
    }

    private func presentSetupWindow() {
        openWindow(id: "welcome")
        NSApplication.shared.activate(ignoringOtherApps: true)
    }
}
