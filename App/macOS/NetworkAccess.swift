import AppKit
import KanonotanKit
import Observation
import Security
import SwiftUI

/// Lets the other computers of the user's private networks use the running model, with a key.
@Observable final class NetworkAccess {
    private static let onKey = "opensNetwork", portKey = "networkPort"
    private let store = TokenStore(service: "Kanonotan", account: "network key")

    private(set) var isOn = false
    private(set) var key: String?
    private(set) var problem: String?
    private(set) var addresses: [String] = []
    private(set) var port = UserDefaults.standard.object(forKey: portKey) as? Int ?? 8010
    @ObservationIgnored private var relay: Relay?
    /// Zero while no model of the app runs: another program on the usual port is not opened to the network.
    @ObservationIgnored private var target = 0

    /// At the opening of the app.
    func resume() { if UserDefaults.standard.bool(forKey: Self.onKey) { open() } }

    func set(_ on: Bool) {
        UserDefaults.standard.set(on, forKey: Self.onKey)
        if on { open() } else { close() }
    }

    func aim(at port: Int) {
        target = port
        relay?.aim(at: port)
    }

    func setPort(_ new: Int) {
        let new = min(max(new, 1024), 65_535)
        guard new != port else { return }
        port = new
        UserDefaults.standard.set(new, forKey: Self.portKey)
        if isOn { close(); open() }
    }

    /// The old one no longer works.
    func renewKey() {
        do {
            try store.save(Self.newKey())
            if isOn { close(); open() }
        } catch { problem = String(localized: "The keychain refused the key.") }
    }

    func refresh() { addresses = Relay.addresses() }

    private func open() {
        refresh()
        do {
            var key = try store.token()
            if key == nil {
                try store.save(Self.newKey())
                key = try store.token()
            }
            guard let key else { throw TokenStore.Failure(status: errSecItemNotFound) }
            relay = try Relay(port: port, reach: .network(key: key), target: target)
            (self.key, isOn, problem) = (key, true, nil)
        } catch is TokenStore.Failure {
            problem = String(localized: "The keychain refused the key.")
        } catch { problem = String(localized: "The port \(port) is in use. Choose another one.") }
    }

    private func close() {
        relay?.stop()
        (relay, isOn, problem) = (nil, false, nil)
    }

    private static func newKey() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 24)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        guard status == errSecSuccess else { throw TokenStore.Failure(status: status) }
        return "kn-" + bytes.map { String(format: "%02x", $0) }.joined()
    }
}

/// On the page of the server.
struct NetworkSection: View {
    @Environment(AppModel.self) private var app
    @State private var isKeyShown = false
    @State private var isRenewing = false
    @State private var port = 0

    private var network: NetworkAccess { app.network }

    var body: some View {
        Section {
            Toggle(isOn: Binding { network.isOn } set: { network.set($0) }) {
                Text("Let your other computers use the model")
                Text("Those of your private networks only, and with a key.")
            }
            if let problem = network.problem { Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
            if network.isOn || network.problem != nil {
                TextField("Port", value: $port, format: .number.grouping(.never)).onSubmit { network.setPort(port); port = network.port }
            }
            if network.isOn {
                if network.addresses.isEmpty { Text("This Mac is on no private network.").foregroundStyle(.secondary) }
                ForEach(network.addresses, id: \.self) { address in
                    let full = "http://\(address):\(network.port)/v1"
                    LabeledContent {
                        Text(verbatim: full).monospaced().textSelection(.enabled)
                        CopyButton(title: "Copy", text: full)
                    } label: {
                        Text("Address")
                        Text("For Claude Code and apps made for Claude, without /v1.")
                    }
                }
                LabeledContent("Key") {
                    let key = network.key ?? ""
                    Text(verbatim: isKeyShown ? key : String(repeating: "•", count: 16)).monospaced().lineLimit(1).truncationMode(.middle)
                    Button(isKeyShown ? "Hide" : "Show") { isKeyShown.toggle() }
                    CopyButton(title: "Copy", text: key)
                    Button("New Key…") { isRenewing = true }
                }
                .confirmationDialog("Replace the key?", isPresented: $isRenewing) {
                    Button("Replace", role: .destructive) { network.renewKey() }
                } message: { Text("The computers that use the current one must get the new one.") }
                LabeledContent("Model name") { Text(verbatim: ServeSettings.clientName).monospaced().textSelection(.enabled) }
            }
        } header: {
            Text("Other computers")
        } footer: {
            Text("What they exchange with this Mac is not encrypted: use it on a network you trust. The apps of this Mac need no key.")
        }
        .onAppear { port = network.port; network.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in network.refresh() }
    }
}
