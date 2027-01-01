import AppKit
import KanonotanKit
import Network
import Observation
import Security
import SwiftUI
import SystemConfiguration

/// Lets the other computers of the user's private networks use the running model, with a key.
@Observable final class NetworkAccess {
    private static let onKey = "opensNetwork", portKey = "networkPort", secureKey = "encryptsNetwork"
    private let store = TokenStore(service: "Kanonotan", account: "network key")
    private let authorityStore = TokenStore(service: "Kanonotan", account: "network certificate")

    /// For the guests of the user, who have the key.
    private(set) var isOn = false
    /// For them, or for the Macs of the swarm, who have secrets of their own.
    private(set) var isOpen = false
    private(set) var key: String?
    private(set) var problem: String?
    private(set) var addresses: [String] = []
    private(set) var port = UserDefaults.standard.object(forKey: portKey) as? Int ?? 8010
    private(set) var isSecure = UserDefaults.standard.bool(forKey: secureKey)
    @ObservationIgnored private var gate: SwarmGate?
    /// The swarm is always encrypted, and the guests come through the same port.
    private(set) var hasSwarm = false
    var encrypts: Bool { isSecure || hasSwarm }
    /// What the other computers must trust, while the access is encrypted.
    private(set) var certificate: String?
    /// Who asked from another computer, without what they asked.
    let visitors = TextRecorder(keepsText: false)
    /// The names of their computers, by address, where the network knows them.
    private(set) var names: [String: String] = [:]
    @ObservationIgnored private var asked: Set<String> = []
    @ObservationIgnored private var watch: NWPathMonitor?
    @ObservationIgnored private var relay: Relay?
    /// Zero while no model of the app runs: another program on the usual port is not opened to the network.
    @ObservationIgnored private var target = 0

    /// At the opening of the app.
    func resume() { if wantsGuests, !isOpen { open() } }

    private var wantsGuests: Bool { UserDefaults.standard.bool(forKey: Self.onKey) }

    /// Nil when this Mac is of no swarm.
    func open(to gate: SwarmGate?) {
        guard gate !== self.gate || gate != nil && !isOpen else { return }
        (self.gate, hasSwarm) = (gate, gate != nil)
        again()
    }

    private func again() {
        close()
        if wantsGuests || gate != nil { open() }
    }

    /// What the other Macs of the swarm must know of this one.
    func own(_ id: UUID) -> SwarmPeer? {
        let places = Relay.addresses()
        guard !places.isEmpty, let certificate = try? authority().pem else { return nil }
        return SwarmPeer(id: id, name: Machines.ownName, addresses: places, port: port, certificate: certificate)
    }

    func set(_ on: Bool) {
        UserDefaults.standard.set(on, forKey: Self.onKey)
        again()
    }

    func aim(at port: Int) {
        target = port
        relay?.aim(at: port)
    }

    func setSecure(_ on: Bool) {
        isSecure = on
        UserDefaults.standard.set(on, forKey: Self.secureKey)
        if isOpen { again() }
    }

    func url(_ address: String) -> String { "\(certificate == nil ? "http" : "https")://\(address):\(port)" }

    /// Looks for the name once; the address stays where there is none.
    func name(_ address: String) {
        guard asked.insert(address).inserted else { return }
        Task { if let name = await Task.detached(operation: { Self.lookUp(address) }).value { names[address] = name } }
    }

    private nonisolated static func lookUp(_ address: String) -> String? {
        var place = sockaddr_in(), name = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        (place.sin_len, place.sin_family) = (UInt8(MemoryLayout<sockaddr_in>.size), sa_family_t(AF_INET))
        guard inet_pton(AF_INET, address, &place.sin_addr) == 1 else { return nil }
        let status = withUnsafePointer(to: &place) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getnameinfo($0, socklen_t(MemoryLayout<sockaddr_in>.size), &name, socklen_t(name.count), nil, 0, NI_NAMEREQD) } }
        let whole = String(decoding: name.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        return status == 0 ? whole.split(separator: ".").first.map(String.init) : nil
    }

    func setPort(_ new: Int) {
        let new = min(max(new, 1024), 65_535)
        guard new != port else { return }
        port = new
        UserDefaults.standard.set(new, forKey: Self.portKey)
        if isOpen || problem != nil { again() }
    }

    /// The old one no longer works.
    func renewKey() {
        do {
            try store.save(Self.newKey())
            if isOpen { again() }
        } catch { problem = String(localized: "The keychain refused the key.") }
    }

    func refresh() {
        let new = Relay.addresses()
        guard new != addresses else { return }
        // The certificate names the addresses: new ones want a new one. What ran on the old ones is cut anyway.
        let isNew = !Set(new).isSubset(of: addresses)
        addresses = new
        if isOpen, certificate != nil, isNew { again() }
    }

    private func follow() {
        guard watch == nil else { return }
        let new = NWPathMonitor()
        new.pathUpdateHandler = { [weak self] _ in Task { @MainActor in self?.refresh() } }
        new.start(queue: .main)
        watch = new
    }

    private func open() {
        addresses = Relay.addresses()
        do {
            var key = try store.token()
            if key == nil {
                try store.save(Self.newKey())
                key = try store.token()
            }
            guard let key else { throw TokenStore.Failure(status: errSecItemNotFound) }
            let authority = encrypts ? try authority() : nil
            let identity = try authority?.identity(addresses: addresses + ["127.0.0.1"], names: [Self.localName].compactMap(\.self))
            relay = try Relay(port: port, reach: .network(key: wantsGuests ? key : "", identity: identity, swarm: gate), target: target, recorder: visitors)
            (self.key, certificate, isOpen, isOn, problem) = (key, authority?.pem, true, wantsGuests, nil)
            follow()
        } catch is TokenStore.Failure {
            problem = String(localized: "The keychain refused the key.")
        } catch { problem = String(localized: "The port \(port) is in use. Choose another one.") }
    }

    private func close() {
        relay?.stop()
        (relay, certificate, isOpen, isOn, problem) = (nil, nil, false, false, nil)
        watch?.cancel()
        watch = nil
    }

    @ObservationIgnored private var known: PrivateAuthority?

    /// Always the same one: the other computers keep its certificate.
    private func authority() throws -> PrivateAuthority {
        if let known { return known }
        let kept = try authorityStore.token().flatMap(PrivateAuthority.init(stored:)), own = try kept ?? PrivateAuthority()
        if kept == nil { try authorityStore.save(own.stored) }
        known = own
        return own
    }

    private static var localName: String? { (SCDynamicStoreCopyLocalHostName(nil) as String?).map { $0 + ".local" } }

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
            if network.isOn || network.problem != nil {
                Toggle(isOn: Binding { network.encrypts } set: { network.setSecure($0) }) {
                    Text("Encrypt what they exchange")
                    Text("The commands below carry the certificate of this Mac. Other apps must be told to trust it.")
                }
                .disabled(network.hasSwarm)
                .help(network.hasSwarm ? "A swarm is always encrypted." : "")
            }
            if network.isOn {
                RemoteCommands(network: network)
                if network.addresses.isEmpty { Text("This Mac is on no private network.").foregroundStyle(.secondary) }
                ForEach(network.addresses, id: \.self) { address in
                    let full = network.url(address) + "/v1"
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
                if let certificate = network.certificate {
                    LabeledContent("Certificate") { CopyButton(title: "Copy", text: certificate) }
                }
                LabeledContent("Model name") { Text(verbatim: ServeSettings.clientName).monospaced().textSelection(.enabled) }
            }
        } header: {
            Text("Other computers")
        } footer: {
            if network.encrypts {
                Text("The key and the texts are encrypted on the network. The apps of this Mac need no key.")
            } else {
                Text("What they exchange with this Mac is not encrypted: use it on a network you trust. The apps of this Mac need no key.")
            }
        }
        .onAppear { port = network.port; network.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in network.refresh() }
    }
}

/// Opens an agent on another computer, with nothing else to set there.
private struct RemoteCommands: View {
    @Environment(AppModel.self) private var app
    let network: NetworkAccess
    @State private var place: String?

    var body: some View {
        if let address = place.flatMap({ network.addresses.contains($0) ? $0 : nil }) ?? network.addresses.first, let key = network.key {
            if network.addresses.count > 1 {
                Picker("Network of the other computer", selection: Binding { address } set: { place = $0 }) {
                    ForEach(network.addresses, id: \.self) { Text(verbatim: $0).tag($0) }
                }
            }
            LabeledContent {
                if let context = app.server.status?.contextTokens {
                    let remote = RemoteAgent(address: network.url(address), key: key, context: context, certificate: network.certificate)
                    ForEach(RemoteAgent.agents) { agent in
                        if let command = remote.command(for: agent) { CopyButton(title: "\(agent.title)", text: command) }
                    }
                } else { Text("Once a model runs").foregroundStyle(.secondary) }
            } label: {
                Text("Copy a command")
                Text("Paste it in the terminal of the other computer, a Mac or a PC with Linux, where the agent is installed. It holds your key.")
            }
        }
    }
}
