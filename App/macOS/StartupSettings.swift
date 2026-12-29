import KanonotanKit
import ServiceManagement
import SwiftUI

/// Kanonotan and its last model, ready without a click.
struct StartupSettings: View {
    @AppStorage(AppModel.resumesKey) private var resumes = false
    @State private var status = SMAppService.mainApp.status
    @State private var problem: String?

    var body: some View {
        Section {
            Toggle("Open Kanonotan at login", isOn: Binding { status == .enabled || status == .requiresApproval } set: { set($0) })
            if status == .requiresApproval {
                LabeledContent("macOS waits for your approval.") { Button("Open Login Items…") { SMAppService.openSystemSettingsLoginItems() } }
            }
            if let problem { Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
            Toggle("Start the last model when Kanonotan opens", isOn: $resumes)
        } header: {
            Text("Startup")
        } footer: {
            Text("At login, Kanonotan opens without its window when its icon is in the menu bar.")
        }
        // It can be changed in System Settings too.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in status = SMAppService.mainApp.status }
    }

    private func set(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            problem = nil
        } catch { problem = error.localizedDescription }
        status = SMAppService.mainApp.status
    }
}
