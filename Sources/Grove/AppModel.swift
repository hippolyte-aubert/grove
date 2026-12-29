import AppKit
import GroveCore

@MainActor
final class AppModel: ObservableObject {
    static let shared = AppModel()
    let account = AccountModel()

    @Published var tabs: [RepoModel] = []
    /// nil shows the start page.
    @Published var activeID: String? { didSet { save(); active?.updateWorktreeStatus() } }
    @Published private(set) var recents: [String]
    @Published var error: String?
    /// Set with `error` when signing in again in the browser is what's needed.
    @Published private(set) var signOnPage: URL?
    @Published var showClone = false
    @Published private(set) var cloning: String?
    private var cloneTask: Task<Void, Never>?
    private let defaults = UserDefaults.standard
    private var restoring = true

    var active: RepoModel? { tabs.first { $0.id == activeID } }

    init() { recents = defaults.stringArray(forKey: "recents") ?? [] }

    func restore() async {
        var open = defaults.stringArray(forKey: "openTabs") ?? []
        var arguments = Array(CommandLine.arguments.dropFirst())
        #if DEBUG
        if UICheck.isRunning { open = []; arguments = UICheck.repositories }
        #endif
        let last = defaults.string(forKey: "activeTab")
        for path in open where FileManager.default.fileExists(atPath: path) {
            await openRepository(URL(fileURLWithPath: path), quietly: true)
        }
        // `Grove /path/to/repo` opens that folder.
        let requested = arguments.filter { path in
            var isFolder: ObjCBool = false
            return path.hasPrefix("/") && FileManager.default.fileExists(atPath: path, isDirectory: &isFolder) && isFolder.boolValue
        }.map { URL(fileURLWithPath: $0) }
        for url in requested { await openRepository(url) }
        if requested.isEmpty { activeID = tabs.first { $0.id == last }?.id ?? tabs.first?.id }
        #if DEBUG
        if UICheck.isRunning { return }  // leave saved tabs and accounts alone
        #endif
        restoring = false
        save()
        await account.restore()
        for tab in tabs { await tab.loadHostedData() }
    }

    private func save() {
        guard !restoring else { return }
        defaults.set(tabs.map(\.id), forKey: "openTabs")
        defaults.set(activeID, forKey: "activeTab")
    }

    func openRepository(_ url: URL, quietly: Bool = false) async {
        do {
            let git = try await GitRepository.open(url)
            if !tabs.contains(where: { $0.id == git.root.path }) {
                let model = RepoModel(git: git, account: account)
                tabs.append(model)
                Task { await model.start() }
            }
            activeID = git.root.path
            recents = Array(([git.root.path] + recents.filter { $0 != git.root.path }).prefix(20))
            defaults.set(recents, forKey: "recents")
        } catch {
            guard !quietly else { return }
            self.error = error.localizedDescription.contains("not a git repository")
                ? "“\(url.lastPathComponent)” isn't a Git repository. Use Create to start one there."
                : error.localizedDescription
        }
    }

    func close(_ tab: RepoModel) {
        guard let index = tabs.firstIndex(where: { $0.id == tab.id }) else { return }
        tabs.remove(at: index)
        if activeID == tab.id { activeID = tabs.isEmpty ? nil : tabs[min(index, tabs.count - 1)].id }
        save()
    }

    func forget(_ path: String) {
        recents.removeAll { $0 == path }
        defaults.set(recents, forKey: "recents")
    }

    func chooseFolder(_ prompt: String, canCreate: Bool = false) -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = canCreate
        panel.prompt = prompt
        return panel.runModal() == .OK ? panel.url : nil
    }

    func openPanel() {
        if let url = chooseFolder("Open") { Task { await openRepository(url) } }
    }

    func createPanel() {
        guard let url = chooseFolder("Create Repository", canCreate: true) else { return }
        Task {
            do {
                if FileManager.default.fileExists(atPath: url.appendingPathComponent(".git").path) {
                    await openRepository(url)
                    return
                }
                await openRepository(try await GitRepository.initialize(at: url).root)
            } catch { self.error = error.localizedDescription }
        }
    }

    func clone(_ source: String, into folder: URL, name: String) {
        cloning = "Cloning \(name)…"
        cloneTask = Task {
            do {
                let repo = try await GitRepository.clone(source, to: folder.appendingPathComponent(name),
                                                         credentials: await account.credentials(for: [source])) { chunk in
                    let line = chunk.split(whereSeparator: { $0 == "\r" || $0 == "\n" }).last.map(String.init)
                    Task { @MainActor in if self.cloning != nil, let line { self.cloning = line } }
                }
                cloning = nil
                showClone = false
                await openRepository(repo.root)
            } catch {
                cloning = nil
                guard !Task.isCancelled else { return }
                signOnPage = account.signOnPage(in: error)
                self.error = signOnPage == nil ? account.explain(error) : "Your single sign-on has ended. Sign in again in your browser, then clone once more."
            }
        }
    }
    func cancelClone() {
        cloneTask?.cancel()
        cloning = nil
    }
}
