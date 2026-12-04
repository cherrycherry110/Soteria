import AppKit
import SwiftUI

@main
struct CodeFlasherApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var model = AppModel.shared

    var body: some Scene {
        // One window. A second window on the same bands would only invite two
        // operations at once.
        Window("CodeFlasher", id: "main") {
            ContentView()
                .environment(model)
        }
        .defaultSize(width: 1120, height: 840)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Choose Firmware Folder…") { model.chooseFolder() }
                    .keyboardShortcut("o")
                    .disabled(model.busy)
            }
            CommandMenu("Band") {
                Button("Read Status") { Task { await model.readSelected() } }
                    .keyboardShortcut("r")
                    .disabled(model.busy || model.selected?.mode != .application)
                Button("Standby") { Task { await model.standbySelected() } }
                    .disabled(model.busy || model.selected?.mode != .application)
                Button("Read Endurance Log") { Task { await model.loadLog() } }
                    .disabled(model.busy || model.selected?.mode != .application)
                Divider()
                Button("Build Only") { Task { await model.buildSelected() } }
                    .keyboardShortcut("b")
                    .disabled(model.busy || model.report?.recognized != true)
                Button("Flash…") { model.requestFlash() }
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(model.busy || model.flashBlockedReason != nil)
                Divider()
                Button("Show Backups and History") { model.revealSupportFolder() }
            }
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    /// Closing the window mid-flash keeps the app (and the flash) running.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        MainActor.assumeIsolated { !AppModel.shared.busy }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        MainActor.assumeIsolated { AppModel.shared.terminationReply() }
    }
}
