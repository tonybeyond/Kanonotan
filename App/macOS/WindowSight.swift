import AppKit
import SwiftUI

extension View {
    /// Tells whether any part of the window is on screen: closed, minimized or covered, it needs no fresh figures.
    func onSight(_ changed: @escaping (Bool) -> Void) -> some View { background(WindowSight(changed: changed)) }
}

private struct WindowSight: NSViewRepresentable {
    let changed: (Bool) -> Void

    func makeNSView(context: Context) -> Watcher { Watcher(changed: changed) }
    func updateNSView(_ view: Watcher, context: Context) {}

    final class Watcher: NSView {
        private let changed: (Bool) -> Void

        init(changed: @escaping (Bool) -> Void) {
            self.changed = changed
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { nil }

        override func viewWillMove(toWindow new: NSWindow?) {
            NotificationCenter.default.removeObserver(self)
            if let new { NotificationCenter.default.addObserver(self, selector: #selector(look), name: NSWindow.didChangeOcclusionStateNotification, object: new) }
        }

        override func viewDidMoveToWindow() { look() }

        @objc private func look() {
            let isSeen = window?.occlusionState.contains(.visible) ?? false
            // Not during an update of the views.
            Task { changed(isSeen) }
        }
    }
}
