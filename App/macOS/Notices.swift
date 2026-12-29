import AppKit
import KanonotanKit
import SwiftUI
import UserNotifications

/// Tells what happens while the user is in another app.
enum Notices {
    static let key = "notifies"

    /// Nothing while Kanonotan is in front: its window says it.
    static func post(_ title: String, _ body: String) {
        guard UserDefaults.standard.bool(forKey: key), !NSApp.isActive else { return }
        let content = UNMutableNotificationContent()
        (content.title, content.body, content.sound) = (title, body, .default)
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }

    /// Whether macOS lets the app show them; asks the user the first time.
    static func ask() async -> Bool { (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])) ?? false }
}

struct NoticeSettings: View {
    @AppStorage(Notices.key) private var notifies = false
    @AppStorage(AppModel.idleKey) private var idleMinutes = 0
    @State private var refused = false

    var body: some View {
        Section {
            Toggle("Notify me while I use another app", isOn: $notifies)
                .onChange(of: notifies) { if notifies { Task { refused = !(await Notices.ask()) } } }
            if notifies, refused {
                LabeledContent("macOS does not let Kanonotan notify you.") {
                    Button("Open Notification Settings…") {
                        if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") { NSWorkspace.shared.open(url) }
                    }
                }
            }
        } header: {
            Text("Notifications")
        } footer: {
            Text("When a model is ready, a download or a comparison ends, or the server stops by itself.")
        }
        .task { if notifies { refused = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus == .denied } }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { refused = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus == .denied }
        }
        Section {
            Picker("Stop the model after", selection: $idleMinutes) {
                Text("Never").tag(0)
                ForEach([30, 60, 120, 240], id: \.self) { Text(Duration.seconds($0 * 60), format: .units(allowed: [.hours, .minutes], width: .wide)).tag($0) }
            }
        } header: {
            Text("Without requests")
        } footer: {
            Text("Splash already frees the model's memory after 10 minutes without a request, and loads it again for the next one. A stopped model does not come back by itself: you start it again.")
        }
    }
}
