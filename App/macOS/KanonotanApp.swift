import SwiftUI

@main struct KanonotanApp: App {
    @State private var model = AppModel()

    var body: some Scene {
        Window("Kanonotan", id: "main") {
            BrowserView().environment(model).frame(minWidth: 860, minHeight: 540)
        }
        .defaultSize(width: 1080, height: 720)
        Settings { AccountView().environment(model) }
    }
}
