import Foundation
import KanonotanKit
import Observation
import SwiftUI

@Observable final class AppModel {
    enum Loading: Equatable { case idle, running, failed(String) }

    enum Item: Hashable {
        case server
        case comparison
        case suggestions
        case history
        case machines
        case installed(InstalledModel.ID)
        case hub(HubModel)
        case local(LocalModel.ID)
    }

    /// The context assumed where the user leaves it to Splash.
    static let defaultContext = ServeSettings.usualContext
    private static let folder = URL.applicationSupportDirectory.appending(path: "Kanonotan")

    let mac = MacCapacity.current()
    let gpuCores = MacCapacity.gpuCores()
    /// What the Mac uses now. Fresh while the main window is on screen.
    private(set) var load: MacLoad
    @ObservationIgnored private var meter = MacMeter()
    /// For the swarm, also with no window on screen.
    @ObservationIgnored private var swarmMeter = MacMeter()
    @ObservationIgnored private var swarmLoad: (load: MacLoad, at: ContinuousClock.Instant)?
    let library: ModelLibrary
    let local = LocalLibrary(file: folder.appending(path: "folders.json"))
    let server = ServerController(log: .libraryDirectory.appending(path: "Logs/Kanonotan/server.log"))
    let comparison = Comparison()
    let history = MeasureHistory(file: folder.appending(path: "history.json"))
    let network = NetworkAccess()
    let machines = Machines(file: folder.appending(path: "computers.json"))
    /// Nil for a build from source.
    @ObservationIgnored var appUpdater: Updater?
    let swarm = SwarmControl(file: folder.appending(path: "swarm.json"))
    let watch = ComputerWatch()
    static let idleKey = "idleStopMinutes"
    static let textsKey = "keepsTexts"
    /// The next one to compare models on.
    var question = ""
    private(set) var runtime: SplashRuntime?
    /// For the models Splash does not run.
    private(set) var llama = LlamaRuntime.find()
    /// Those made for one architecture, by its name.
    private(set) var recipes = AppModel.findRecipes()
    var selection: Item? = .server

    private let store = SettingsStore(file: folder.appending(path: "settings.json"))
    /// The settings kept for each model.
    private(set) var settings: [String: ServeSettings] = [:]
    private var profiles: [String: ModelProfiles] = [:]
    private(set) var settingsProblem: String?
    @ObservationIgnored private var saving: Task<Void, Never>?
    /// What each model showed of itself while it ran.
    private(set) var facts: [String: ModelFacts] = [:]
    private static let factsFile = folder.appending(path: "facts.json")
    private let tokens = TokenStore(service: "Kanonotan")

    var query = ""
    private(set) var results: [HubModel] = []
    private(set) var searching = Loading.idle
    private(set) var hasToken = false
    private var token: String?

    init() {
        load = meter.read()
        let found = SplashRuntime.find()
        (runtime, library, splashVersion) = (found, ModelLibrary(runtime: found), found?.version)
        token = try? tokens.token()
        hasToken = token != nil
        facts = (try? Data(contentsOf: Self.factsFile)).flatMap { try? JSONDecoder().decode([String: ModelFacts].self, from: $0) } ?? [:]
        server.learned = { [weak self] in self?.learn($0, $1) }
        if let mine = ToolQuestion.load(from: Self.toolsFile) { server.toolQuestions = mine }
        server.found = { [weak self] in self?.record($0, $1) }
        server.changed = { [weak self] in
            guard let self else { return }
            aim()
            machines.hereChanged()
            tell($0, $1)
        }
        server.keepsTexts = { UserDefaults.standard.bool(forKey: Self.textsKey) }
        server.takenPorts = { [weak self] in self.map { [$0.network.port, $0.machines.port] } ?? [] }
        machines.here = { [weak self] in
            guard let self, server.state == .ready else { return nil }
            // Splash answers one request after another.
            let slots = server.engine == .llama ? server.model.flatMap { self.settings[$0]?.concurrentRequests } ?? 1 : 1
            return (server.port, NodeHealth(model: ServeSettings.clientName, context: server.status?.contextTokens, slots: slots, sharesContext: slots > 1, title: server.model))
        }
        machines.moved = { [weak self] in self?.aim() }
        machines.loads = { [weak self] in
            guard let self else { return [:] }
            var all = Dictionary(uniqueKeysWithValues: await swarm.loads().map { ($0.key.uuidString, $0.value) })
            all[Fleet.Member.here] = currentLoad()
            return all
        }
        server.idleLimit = {
            let minutes = UserDefaults.standard.integer(forKey: Self.idleKey)
            return minutes > 0 ? .seconds(minutes * 60) : nil
        }
        library.ended = { [weak self] id, failure in
            Notices.post(failure == nil ? String(localized: "Download complete") : String(localized: "The download failed"), failure.map { id + "\n" + Self.words($0) } ?? id)
            Task { await self?.local.refresh() }
        }
        swarm.begin(in: self)
    }

    /// The other computers ask the model of this Mac, or all of the swarm where this Mac is its primary.
    func aim() {
        // On a secondary, the door of its own apps is locked: the primary, let in by the gate, goes past it.
        let own = server.refusal == nil ? server.port : server.enginePort
        network.aim(at: machines.isPrimary && machines.isOn ? machines.port : server.isRunning ? own : 0)
    }

    private static let toolsFile = folder.appending(path: "tool-questions.json")

    func saveToolQuestions(_ questions: [ToolQuestion]) throws {
        try ToolQuestion.save(questions, to: Self.toolsFile)
        server.toolQuestions = questions
    }

    /// The windows on screen, by name.
    @ObservationIgnored private var seen: Set<String> = []

    func sees(_ window: String, _ isSeen: Bool) {
        if isSeen { seen.insert(window) } else { seen.remove(window) }
        if server.isSeen != !seen.isEmpty { server.isSeen.toggle() }
    }

    func isOnSight(_ window: String) -> Bool { seen.contains(window) }

    /// Read again only after a moment: the processor is measured since the time before.
    func freshLoad() -> MacLoad {
        if let swarmLoad, .now - swarmLoad.at < .seconds(2) { return swarmLoad.load }
        let new = swarmMeter.read()
        swarmLoad = (new, .now)
        return new
    }

    /// Until the task of the window ends.
    func watchLoad() async {
        while !Task.isCancelled {
            if seen.contains("main") { load = meter.read() }
            try? await Task.sleep(for: .seconds(2))
        }
    }

    private func record(_ model: String, _ finding: ServerController.Finding) {
        let profile = profiles(for: model).active
        switch finding {
        case .speed(let reading, let writing):
            var measure = Measure(kind: .speed, model: model, profile: profile)
            (measure.reading, measure.writing) = (reading, writing)
            history.add([measure])
        case .tools(let score):
            var measure = Measure(kind: .tools, model: model, profile: profile)
            measure.tools = score
            history.add([measure])
        }
    }

    /// A comparison starts and stops models of its own, and tells its end itself.
    private func tell(_ old: ServerController.State, _ new: ServerController.State) {
        guard !comparison.isRunning, let model = server.model else { return }
        switch (old, new) {
        case (.starting, .ready): Notices.post(String(localized: "The model is ready"), model)
        case (_, .failed(let reason)): Notices.post(String(localized: "The server stopped"), model + "\n" + reason)
        case (_, .stopped) where server.stoppedIdle: Notices.post(String(localized: "The model was stopped"), String(localized: "\(model) had no request for a while."))
        default: break
        }
    }

    private func learn(_ model: String, _ new: ModelFacts) {
        let old = facts[model]
        var reasoning = new.reasoning ?? old?.reasoning
        if reasoning?.usual == nil { reasoning?.usual = old?.reasoning?.usual }
        facts[model] = ModelFacts(reasoning: reasoning, reading: new.reading ?? old?.reading, writing: new.writing ?? old?.writing, tools: new.tools ?? old?.tools)
        // Lost, it is learned again at the next start.
        try? JSONEncoder().encode(facts).write(to: Self.factsFile, options: .atomic)
    }

    /// The server's word, else what is known of the family; nil where neither tells.
    func reasoning(_ model: String, architecture: String?) -> Reasoning? {
        let family = Reasoning(architecture: architecture, name: model)
        guard var known = facts[model]?.reasoning else { return family }
        known.usual = known.usual ?? family?.usual.flatMap { known.efforts.contains($0) ? $0 : nil }
        return known
    }

    func wait(_ model: String, shape: ModelShape?) -> AgentWait? {
        facts[model]?.reading.flatMap(AgentWait.init(measured:)) ?? AgentWait(shape: shape, gpuCores: gpuCores)
    }

    /// Splash's own models, as their files on this Mac describe them.
    func cached(_ model: String) -> LocalModel? { local.models.first { $0.place.kind == .splash && $0.name == model } }

    func load() async {
        for model in await store.models() {
            let kept = await store.settings(for: model)
            // What the user changed meanwhile counts.
            let others = await store.profiles(for: model)
            if settings[model] == nil, profiles[model] == nil { (settings[model], profiles[model]) = (kept, others) }
        }
        // An update of the app may have come meanwhile, with a server to start again.
        // Not that of an update that failed long ago.
        let resumesOnce = (UserDefaults.standard.object(forKey: Self.resumesOnceKey) as? Date).map { abs($0.timeIntervalSinceNow) < 600 } ?? false
        UserDefaults.standard.removeObject(forKey: Self.resumesOnceKey)
        if resumesOnce || UserDefaults.standard.bool(forKey: Self.resumesKey) { (toResume, resumesUntil) = (UserDefaults.standard.string(forKey: Self.lastKey), .now + 120) }
        await library.refresh()
        await local.refresh()
        network.resume()
        machines.resume()
        resume()
        offersLast = !resumesOnce && !UserDefaults.standard.bool(forKey: Self.resumesKey)
    }

    // MARK: The last model

    static let resumesKey = "resumesModel"
    /// After an update that another Mac asked for: nobody is there to start the model again.
    static let resumesOnceKey = "resumesModelOnce"
    private static let lastKey = "lastModel"
    private var lastName = UserDefaults.standard.string(forKey: lastKey)
    /// Once per opening, until the user answers or starts a model.
    private var offersLast = false

    /// The last model that was started, if it is still there and can start.
    var lastModel: Startable? {
        guard canStart, let lastName else { return nil }
        return startable.first { $0.key == lastName && !isLeaving($0) }
    }

    /// The one to propose at the opening of the app.
    var offered: Startable? { offersLast ? lastModel : nil }

    func answerOffer(start model: Startable?, always: Bool = false) {
        offersLast = false
        if always { UserDefaults.standard.set(true, forKey: Self.resumesKey) }
        if let model, canStart { launch(model, port: UserDefaults.standard.object(forKey: "port") as? Int ?? 8000) }
    }

    @ObservationIgnored private var toResume: String?
    /// Its disk may come a little later; long after, a start would only surprise.
    @ObservationIgnored private var resumesUntil = Date.distantPast

    private func resume() {
        guard let name = toResume else { return }
        guard Date.now < resumesUntil else { toResume = nil; return }
        guard canStart, let model = startable.first(where: { $0.key == name }) else { return }
        launch(model, port: UserDefaults.standard.object(forKey: "port") as? Int ?? 8000)
    }

    /// Splash may have been installed, or models changed, while another app was in front.
    func refresh() async {
        if runtime == nil { runtime = .find(); library.runtime = runtime }
        (llama, recipes) = (.find(), Self.findRecipes())
        if library.current == nil { await library.refresh() }
        if local.copy == nil { await local.refresh() }
        splashVersion = runtime?.version
        resume()
        await checkSplashIfDue()
    }

    // MARK: The version of Splash

    static let checksSplashKey = "checksSplash"
    private static let checkedKey = "splashCheckedAt"
    private(set) var splashVersion: String?
    private(set) var splashLatest: String?
    private(set) var checkingSplash = Loading.idle

    /// The newer version there is, if any.
    var splashUpdate: String? {
        guard let splashVersion, let splashLatest, SplashRelease.isNewer(splashLatest, than: splashVersion) else { return nil }
        return splashLatest
    }

    func checkSplash() async {
        guard checkingSplash != .running else { return }
        checkingSplash = .running
        splashVersion = runtime?.version
        do {
            splashLatest = try await SplashRelease.latest()
            checkingSplash = .idle
        } catch { checkingSplash = .failed(String(localized: "GitHub did not tell the latest version. Try again later.")) }
        // After a failure too: the next try can wait.
        UserDefaults.standard.set(Date.now, forKey: Self.checkedKey)
    }

    func checkSplashIfDue() async {
        guard UserDefaults.standard.bool(forKey: Self.checksSplashKey), runtime != nil else { return }
        let last = UserDefaults.standard.object(forKey: Self.checkedKey) as? Date ?? .distantPast
        // What was found is not kept from one opening of the app to the next.
        if abs(last.timeIntervalSinceNow) > 86_400 || splashLatest == nil && checkingSplash == .idle { await checkSplash() }
    }

    func updater(_ homebrew: URL) throws -> URL {
        try SplashRuntime.writeUpdater(in: Self.folder.appending(path: "agents"), homebrew: homebrew)
    }

    // MARK: Suggestions

    private(set) var suggestions: [Suggestion] = []
    private(set) var suggesting = Loading.idle

    func suggest() async {
        guard suggesting != .running else { return }
        (suggesting, suggestions) = (.running, [])
        var problem: (any Error)?
        await withTaskGroup(of: Result<Suggestion?, any Error>.self) { group in
            for id in Self.suggested {
                group.addTask { do { return .success(try await self.suggestion(id)) } catch { return .failure(error) } }
            }
            for await result in group {
                switch result {
                case .success(let found): if let found { suggestions.append(found) }
                case .failure(let error): problem = error
                }
            }
        }
        // One that is gone from the Hub does not spoil the others; the page left meanwhile asks again when it is back.
        if Task.isCancelled { (suggesting, suggestions) = (.idle, []) } else { suggesting = suggestions.isEmpty ? problem.map { .failed(Self.words($0)) } ?? .idle : .idle }
    }

    func settings(for model: String) -> Binding<ServeSettings> {
        Binding { self.settings[model] ?? ServeSettings() } set: { new in
            self.keep(new, self.profiles(for: model), for: model)
        }
    }

    private func keep(_ new: ServeSettings, _ others: ModelProfiles, for model: String) {
        (settings[model], profiles[model]) = (new, others)
        // One after the other: the last change is the one that stays.
        saving = Task { [before = saving] in
            await before?.value
            do { try await store.save(new, profiles: others, for: model); settingsProblem = nil } catch { settingsProblem = Self.words(error) }
        }
    }

    // MARK: Profiles

    func profiles(for model: String) -> ModelProfiles { profiles[model] ?? ModelProfiles() }

    /// The profile in use takes the new name.
    func renameProfile(_ name: String, for model: String) {
        var all = profiles(for: model)
        all.renameActive(name)
        keep(settings[model] ?? ServeSettings(), all, for: model)
    }

    func addProfile(_ name: String, for model: String) {
        let current = settings[model] ?? ServeSettings()
        var all = profiles(for: model)
        all.add(name, from: current)
        keep(current, all, for: model)
    }

    /// Nil for the usual settings.
    func useProfile(_ name: String?, for model: String) {
        var all = profiles(for: model)
        let new = all.select(name, leaving: settings[model] ?? ServeSettings())
        keep(new, all, for: model)
    }

    func removeProfile(for model: String) {
        var all = profiles(for: model)
        let new = all.removeActive(settings[model] ?? ServeSettings())
        keep(new, all, for: model)
    }

    /// Changes the profile of the running model, which starts again with it.
    func restart(with profile: String?, port: Int) {
        guard let name = server.model, server.isRunning, profiles(for: name).active != profile else { return }
        let model = server.local.map(Startable.local) ?? .installed(name)
        change(to: model, port: port, again: true) { [self] in useProfile(profile, for: name) }
    }

    /// The running model, again, for what only a start changes.
    func restart(port: Int) {
        guard let name = server.model, server.isRunning else { return }
        change(to: server.local.map(Startable.local) ?? .installed(name), port: port, again: true)
    }

    /// For the end of the app.
    func finishSaving() async { await saving?.value }

    func fit(_ model: String, size: Int64, shape: ModelShape?, settings other: ServeSettings? = nil, engine: Engine? = nil) -> MemoryFit {
        let settings = other ?? settings[model] ?? ServeSettings()
        let limit = settings.memoryLimitGB.map { min(mac.gpuLimit, Int64(clamping: $0) << 30) } ?? mac.gpuLimit
        // llama.cpp keeps a conversation in 16 bits unless told otherwise.
        let usual = (engine ?? (settings.engine == .llama ? .llama : .splash)) == .llama ? CachePrecision.bf16 : .int8
        return .evaluate(weights: size, shape: shape?.passing(settings.loops), context: min(settings.context ?? Self.defaultContext, shape?.maximumContext ?? .max),
                         precision: settings.cachePrecision.flatMap(CachePrecision.init) ?? usual, limit: limit)
    }

    /// For llama.cpp, without Splash.
    func fetch(_ model: String) { library.fetch(model, textOnly: settings[model]?.textOnly ?? false, hub: hub) }

    /// A variant of the Hub in the cache of this Mac, by its file: alone there, it can have another name.
    func held(_ choice: Choice, of repository: String) -> LocalModel? {
        guard let first = choice.files.first else { return nil }
        return local.models.first { $0.place.kind == .splash && $0.repository == repository && $0.isComplete && $0.files.first?.path.hasSuffix("/" + first) == true }
    }

    func download(_ model: String) {
        library.download(model, textOnly: settings[model]?.textOnly ?? false, token: token)
    }

    // MARK: What is on this Mac

    /// What the cache holds and Splash does not list.
    var unlisted: [LocalModel] {
        local.models.filter { model in model.place.kind == .splash && !library.installed.contains { $0.repository == model.repository } && !library.isFetching(model.repository) }
    }

    /// Where a repository of the Hub already is on this Mac, whichever its variants.
    func places(of repository: String) -> [String] {
        if library.installed.contains(where: { $0.repository == repository && $0.isComplete }) { return ["Splash"] }
        return local.models.filter { $0.repository == repository && $0.isComplete && $0.page != nil }.map(\.place.title)
    }

    func delete(_ installed: String) async {
        await library.remove(installed)
        await local.refresh()
    }

    func delete(_ model: LocalModel) async {
        if model.place.kind == .splash {
            // The other variants stay.
            await library.removeUnlisted(model.repository, only: model.isMLX ? nil : model.files)
            await local.refresh()
        } else {
            await local.delete(model)
        }
    }

    // MARK: What runs a model

    /// Whether llama.cpp may run it: only its first try tells for sure.
    static func suitsLlama(_ model: LocalModel) -> Bool { !model.isMLX && model.isComplete && model.isSpeedUp != true }

    private static let engines = folder.appending(path: "engines")
    private static func findRecipes() -> [String: LlamaRuntime] { LlamaRecipe.all.reduce(into: [:]) { $0[$1.id] = $1.runtime(in: engines) } }

    /// The one that fits this model: the official one would refuse an architecture that has its own.
    func llama(for model: LocalModel) -> LlamaRuntime? { LlamaRecipe.of(model.architecture).map { recipes[$0.id] } ?? llama }

    private func runsWithLlama(_ model: LocalModel) -> Bool { Self.suitsLlama(model) && llama(for: model) != nil }

    func installer(_ recipe: LlamaRecipe) throws -> URL { try recipe.writeInstaller(in: Self.folder.appending(path: "agents"), engines: Self.engines, homebrew: SplashRuntime.homebrew()) }

    func remove(_ recipe: LlamaRecipe) throws {
        try recipe.remove(from: Self.engines)
        recipes = Self.findRecipes()
    }

    /// Those that can run it now, the usual one first.
    func engines(for model: Startable) -> [Engine] {
        switch model {
        case .installed(let id): (runtime == nil ? [] : [.splash]) + (cached(id).map(runsWithLlama) == true ? [.llama] : [])
        case .local(let model):
            // Splash only starts by itself what it lists of the cache.
            (runtime != nil && model.isSupported != false && model.place.kind != .splash ? [.splash] : []) + (runsWithLlama(model) ? [.llama] : [])
        }
    }

    /// The one that starts it, with the settings in use or others. Nil where nothing runs it.
    func engine(for model: Startable, settings other: ServeSettings? = nil) -> Engine? {
        let all = engines(for: model)
        return (other ?? settings[model.name])?.engine.flatMap { all.contains($0) ? $0 : nil } ?? all.first
    }

    func llamaInstaller(_ homebrew: URL) throws -> URL { try LlamaRuntime.writeInstaller(in: Self.folder.appending(path: "agents"), homebrew: homebrew) }
    func llamaUpdater(_ homebrew: URL) throws -> URL { try LlamaRuntime.writeUpdater(in: Self.folder.appending(path: "agents"), homebrew: homebrew) }

    /// Whether the server or a comparison needs the files where they are.
    func isBusy(_ model: Startable) -> Bool { isServing(model) || comparison.isRunning || isLeaving(model) }

    /// A model that can be started, from Splash's cache or from elsewhere on this Mac.
    enum Startable: Hashable {
        case installed(String)
        case local(LocalModel)

        var name: String { switch self { case .installed(let id): id; case .local(let model): model.name } }
        /// To find it again at the next opening.
        var key: String { switch self { case .installed(let id): "splash " + id; case .local(let model): "local " + model.id } }
        /// One of the cache that Splash does not list only runs with llama.cpp.
        var title: String { switch self { case .installed(let id): id; case .local(let model): "\(model.name) (\(model.place.kind == .splash ? Engine.llama.title : model.place.title))" } }
    }

    /// A model with one of its sets of settings, for a comparison.
    struct Contender: Hashable {
        let model: Startable
        let profile: String?
        /// Whether to tell which set it is.
        let hasProfiles: Bool

        var title: String { hasProfiles ? "\(model.title) · \(profile ?? String(localized: "Usual"))" : model.title }
    }

    /// As the model would start now.
    func contender(_ model: Startable) -> Contender {
        let profiles = profiles(for: model.name)
        return Contender(model: model, profile: profiles.active, hasProfiles: !profiles.isEmpty)
    }

    /// The set in use first.
    var contenders: [Contender] {
        startable.flatMap { model in
            let now = contender(model)
            return [now] + ([nil] + profiles(for: model.name).names.map(Optional.some)).filter { $0 != now.profile }.map { Contender(model: model, profile: $0, hasProfiles: true) }
        }
    }

    /// Whether its files are about to go, moved or deleted.
    func isLeaving(_ model: Startable) -> Bool {
        let moved = local.copy.flatMap { $0.isMove ? $0.model : nil }
        return switch model {
        case .installed(let id): library.removing.contains(id) || moved?.place.kind == .splash && moved?.name == id
        case .local(let model): moved?.id == model.id
        }
    }

    /// Whether the server is free: a comparison keeps it from one model to the next.
    var canStart: Bool { !server.isRunning && !comparison.isRunning && !isChanging }

    var startable: [Startable] {
        let all = library.installed.filter(\.isComplete).map { Startable.installed($0.id) }
            + (local.models.filter { $0.place.kind != .splash } + unlisted).filter { $0.isComplete && !local.isAway($0) }.map(Startable.local)
        return all.filter { !isLeaving($0) && engine(for: $0) != nil }
    }

    private func settings(of contender: Contender) -> ServeSettings {
        profiles(for: contender.model.name).settings(of: contender.profile) ?? settings[contender.model.name] ?? ServeSettings()
    }

    @discardableResult func compare(_ question: String, _ models: [Contender], testsTools: Bool, port: Int) -> Task<[Comparison.Entry], Never>? {
        let task = comparison.run(question, testsTools: testsTools, on: server, profiles: models.map(\.profile), models: models.map { one in
            (one.model.name, { @MainActor [weak self] in self?.launch(one.model, port: port, remembers: false, settings: self?.settings(of: one)) })
        })
        if let task {
            Task {
                let entries = await task.value
                history.add(entries.compactMap { Measure($0, question: question) })
                if !task.isCancelled { Notices.post(String(localized: "The comparison is over"), models.map(\.title).joined(separator: "\n")) }
            }
        }
        return task
    }

    static let controlSocket = folder.appending(path: "control/kanonotan.sock")
    /// Why the `kanonotan` command gets no answer.
    private(set) var controlProblem: String?
    @ObservationIgnored private var isListening = false

    /// Answers the `kanonotan` command, once the models are known.
    func listen() {
        guard !isListening else { return }
        do {
            try ControlSocket.listen(at: Self.controlSocket) { [weak self] in await self?.answer($0) ?? AsyncStream { $0.finish() } }
            (isListening, controlProblem) = (true, nil)
        } catch { controlProblem = error.localizedDescription }
    }

    private func answer(_ request: ControlRequest) async -> AsyncStream<ControlReply> {
        func only(_ reply: ControlReply) -> AsyncStream<ControlReply> { AsyncStream { $0.yield(reply); $0.finish() } }
        switch request.command {
        case .status: return only(await status())
        case .port: return only(port())
        case .models, .compare: break
        }
        // Asked again just after an interruption.
        await comparison.ending()
        await refresh()
        // The caller left meanwhile: what the page shows stays.
        guard !Task.isCancelled else { return AsyncStream { $0.finish() } }
        let known = startable
        guard request.command == .compare else { return only(.models(known.map(\.title))) }
        let question = request.question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard runtime != nil || llama != nil else { return only(.refused("Splash is not installed")) }
        guard !question.isEmpty else { return only(.refused("the question is empty")) }
        // Never the user's running model: an agent may be using it, this one included.
        guard !comparison.isRunning else { return only(.refused("a comparison is already running")) }
        guard !server.isRunning else { return only(.refused("a model is running in Kanonotan, and a comparison would stop it")) }
        var chosen: [Startable] = []
        for name in request.models {
            guard let place = ControlCommand.place(of: name, in: known.map { ($0.name, $0.title) }) else {
                return only(.refused("no single model is named \(name); see: kanonotan models"))
            }
            chosen.append(known[place])
        }
        guard chosen.count == 2, chosen[0] != chosen[1] else { return only(.refused("two different models are needed")) }
        let port = UserDefaults.standard.object(forKey: "port") as? Int ?? 8000
        guard let task = compare(question, chosen.map(contender), testsTools: request.testsTools, port: port) else { return only(.refused("a comparison is already running")) }
        return comparison.replies(of: task, question: question, names: chosen.map(\.title))
    }

    func start(_ model: Startable, port: Int) {
        launch(model, port: port)
        selection = .server
    }

    func start(_ model: String, port: Int) { start(.installed(model), port: port) }
    func start(_ model: LocalModel, port: Int) { start(.local(model), port: port) }

    func isServing(_ model: Startable) -> Bool {
        guard server.isRunning else { return false }
        return switch model {
        case .installed(let id): server.local == nil && server.model == id
        case .local(let model): server.local?.id == model.id
        }
    }

    private(set) var isChanging = false

    /// Stops the running model first.
    func change(to model: Startable, port: Int, again: Bool = false, before: () -> Void = {}) {
        guard !isChanging, !comparison.isRunning, again || !isServing(model) else { return }
        before()
        isChanging = true
        Task {
            defer { isChanging = false }
            await server.stop()
            // The server says so a moment after its end.
            while server.isRunning { try? await Task.sleep(for: .milliseconds(50)) }
            if !comparison.isRunning { launch(model, port: port) }
        }
    }

    private func hasRoom(_ name: String, _ size: Int64, _ shape: ModelShape?, _ settings: ServeSettings?) -> Bool {
        fit(name, size: size, shape: shape, settings: settings).verdict == .comfortable
    }

    /// The models of a comparison are not remembered as the last one.
    /// `other` takes the place of the settings in use.
    func launch(_ model: Startable, port: Int, remembers: Bool = true, settings other: ServeSettings? = nil) {
        guard !isLeaving(model), let engine = engine(for: model, settings: other) else { return }
        (toResume, offersLast) = (nil, false)
        if remembers { lastName = model.key; UserDefaults.standard.set(model.key, forKey: Self.lastKey) }
        func suited(_ name: String, _ architecture: String?) -> ServeSettings { (other ?? settings[name] ?? ServeSettings()).suiting(reasoning(name, architecture: architecture)) }
        if engine == .llama {
            let (files, local): (LocalModel?, LocalModel?) = switch model { case .installed(let id): (cached(id), nil); case .local(let model): (model, model) }
            guard let files, let llama = llama(for: files) else { return }
            return server.start(model.name, local: local, files: files, port: port, settings: suited(model.name, files.architecture), runtime: llama)
        }
        guard let runtime else { return }
        switch model {
        case .installed(let id):
            let files = cached(id), size = library.installed.first { $0.id == id }?.size ?? files?.size ?? 0
            server.start(id, port: port, settings: suited(id, files?.architecture), hasRoom: hasRoom(id, size, files?.shape, other), runtime: runtime)
        case .local(let model):
            server.start(model, port: port, settings: suited(model.name, model.architecture), hasRoom: hasRoom(model.name, model.size, model.shape, other), runtime: runtime)
        }
    }

    /// The copy keeps the settings of the original.
    func copy(_ model: LocalModel, isMove: Bool) {
        local.start(model, isMove: isMove) { [self] new in
            if let kept = settings[model.name], settings[new.name] == nil { keep(kept, profiles(for: model.name), for: new.name) }
            if isMove, selection == .local(model.id) || model.place.kind == .splash && selection == .installed(model.name) { selection = .local(new.id) }
            if isMove, model.place.kind == .splash { Task { await library.remove(model.name) } }
        }
    }

    /// Then starts the model that needed it, unless another one was started meanwhile.
    func downloadDraft(_ repository: String, port: Int) {
        guard let name = server.model else { return }
        let local = server.local
        library.downloadDraft(repository, token: token) { [self] in
            if server.missingDraft == repository, server.model == name, server.local == local { start(local.map(Startable.local) ?? .installed(name), port: port) }
        }
    }

    /// For the settings of a model, with no start.
    func fetchSpeedUp(_ repository: String) { library.downloadDraft(repository, token: token) {} }

    func installer(_ homebrew: URL) throws -> URL {
        try SplashRuntime.writeInstaller(in: Self.folder.appending(path: "agents"), homebrew: homebrew)
    }

    /// That of the running model.
    var servedContext: Int { server.status?.contextTokens ?? Self.defaultContext }

    /// What opens an agent on the server from a terminal. Nil for one that only Splash sets up.
    func command(for agent: Agent, port: Int) -> String? {
        server.isRunning && server.engine == .llama ? agent.directCommand(port: port, context: servedContext) : agent.command(port: port)
    }

    /// Writes a script that opens the agent, for the user's terminal.
    func script(for agent: Agent, in folder: URL) throws -> URL? {
        if server.engine == .llama { return try agent.writeDirectScript(in: Self.folder.appending(path: "agents"), port: server.port, context: servedContext, folder: folder) }
        guard let runtime else { return nil }
        return try agent.writeScript(in: Self.folder.appending(path: "agents"), program: runtime.program, port: server.port, folder: folder)
    }

    var hub: HubClient { HubClient(token: token) }

    func search() async {
        let text = query.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { (results, searching) = ([], .idle); return }
        searching = .running
        do {
            // Waits for a pause in the typing; the next keystroke cancels this task.
            try await Task.sleep(for: .milliseconds(350))
            let found = try await hub.search(text).filter { $0.format != .other }
            try Task.checkCancellation()
            (results, searching) = (found, .idle)
        } catch {
            if !Task.isCancelled { searching = .failed(Self.words(error)) }
        }
    }

    /// Checks the token with the Hub before keeping it; returns its account.
    func connect(_ new: String) async throws -> String {
        let new = new.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = try await HubClient(token: new).account()
        try tokens.save(new)
        (token, hasToken) = (new, true)
        return name
    }

    func disconnect() throws {
        try tokens.save(nil)
        (token, hasToken) = (nil, false)
    }

    static func words(_ error: any Error) -> String {
        switch error {
        case HubError.unauthorized: String(localized: "Hugging Face refused the token.")
        case HubError.gated: String(localized: "This model asks you to accept its terms first.")
        case HubError.notFound: String(localized: "Hugging Face does not have this model.")
        case HubError.rateLimited: String(localized: "Too many requests. Try again in a few minutes.")
        case HubError.http(let code): String(localized: "Hugging Face answered with error \(code).")
        case let failure as ModelLibrary.Failure:
            switch failure.kind {
            case "auth": String(localized: "Hugging Face refuses this model: accept its terms on its page, and check your token in Settings.")
            case "not_found": String(localized: "Hugging Face does not have this model.")
            case "offline", "interrupted": String(localized: "The connection to Hugging Face failed. Download again to go on from here.")
            case "damaged": String(localized: "The file that came is not the one Hugging Face announced, and was deleted. Download it again.")
            case "disk": String(localized: "Not enough free disk space for this model.")
            default: failure.message
            }
        case let failure as ModelCopy.Failure:
            switch failure {
            case .space(let needed, let free): String(localized: "Not enough free space: \(needed.formatted(.byteCount(style: .file))) needed, \(free.formatted(.byteCount(style: .file))) free.")
            case .taken(let name): String(localized: "Your models folder already has another file named \(name). Nothing was replaced.")
            case .damaged(let name): String(localized: "The copy of \(name) is not the same as the original, which was not touched. Try again.")
            case .changed(let name): String(localized: "\(name) changed during the copy. Try again.")
            case .sameFolder: String(localized: "This model is already in that folder.")
            }
        case is TokenStore.Failure: String(localized: "The keychain refused the token.")
        default: error.localizedDescription
        }
    }
}
