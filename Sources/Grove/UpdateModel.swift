import AppKit
import GroveCore
import SwiftUI

/// Looks for new versions of Grove, and installs one when asked.
@MainActor
final class UpdateModel: ObservableObject {
    static let shared = UpdateModel()
    static let automatic = "checkForUpdates"

    enum State: Equatable { case idle, checking, available(AppUpdate), installing(AppUpdate) }
    @Published private(set) var state = State.idle
    /// Of the download, in percent.
    @Published private(set) var progress = 0

    /// nil when Grove runs without an app around it, as in development.
    let version = Bundle.main.bundleURL.pathExtension == "app" ? Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String : nil
    private let defaults = UserDefaults.standard
    private let lastCheck = "lastUpdateCheck"
    private let day: TimeInterval = 24 * 60 * 60
    private var loop: Task<Void, Never>?
    private var installation: Task<Void, Never>?

    private let updater: Updater = {
        #if DEBUG
        // A stand-in for GitHub, to try an update without publishing one.
        let environment = ProcessInfo.processInfo.environment
        if let feed = environment["GROVE_UPDATE_FEED"].flatMap(URL.init(string:)), let downloads = environment["GROVE_UPDATE_DOWNLOADS"], let key = environment["GROVE_UPDATE_KEY"] {
            return Updater(source: UpdateSource(feed: feed, downloads: downloads, key: key))
        }
        #endif
        return Updater()
    }()

    /// Checks once a day, also when Grove stays open for weeks.
    func start() {
        guard version != nil, loop == nil else { return }
        defaults.register(defaults: [Self.automatic: true])
        loop = Task {
            while !Task.isCancelled {
                let last = defaults.object(forKey: lastCheck) as? Date ?? .distantPast
                if defaults.bool(forKey: Self.automatic), abs(last.timeIntervalSinceNow) >= day, state == .idle { await check() }
                try? await Task.sleep(for: .seconds(60 * 60))
            }
        }
    }

    /// A check nobody asked for stays quiet when there's nothing new or no connection.
    private func check() async {
        guard let version else { return }
        state = .checking
        let update = try? await updater.update(from: version)
        if let update { state = .available(update) } else { state = .idle }
        defaults.set(Date(), forKey: lastCheck)
    }

    func checkNow() {
        switch state {
        case .checking, .installing: return
        case .available(let update): offer(update); return
        case .idle: break
        }
        guard let version else { return show("Updates aren't available here", "This copy of Grove runs without its app. Build or download Grove.app to get updates.") }
        state = .checking
        Task {
            do {
                let update = try await updater.update(from: version)
                defaults.set(Date(), forKey: lastCheck)
                state = update.map(State.available) ?? .idle
                if let update { offer(update) } else { show("Grove is up to date", "You have the latest version, \(version).") }
            } catch {
                state = .idle
                show("Couldn't check for updates", error.localizedDescription)
            }
        }
    }

    func offer(_ update: AppUpdate) {
        guard state == .available(update) else { return }
        if let obstacle = Updater.obstacle(to: Bundle.main.bundleURL) { return showFailure(update, UpdateError(obstacle)) }
        let size = update.size.formatted(.byteCount(style: .file).locale(Locale(identifier: "en")))
        var text = "You have \(version ?? "an older version"). Grove will download \(size) from GitHub, then close and open again."
        if AppModel.shared.tabs.contains(where: { !$0.message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
            text += "\n\nA commit message you're writing will be lost. Commit or copy it first if you need it."
        }
        ask("Update to Grove \(update.version)?", text, ["Update and Relaunch", "Later", "What's New"]) { [self] choice in
            if choice == 0 { install(update) } else if choice == 2 { NSWorkspace.shared.open(update.page) }
        }
    }

    private func install(_ update: AppUpdate) {
        guard state == .available(update) else { return }
        state = .installing(update)
        progress = 0
        installation = Task {
            do {
                let app = Bundle.main.bundleURL
                try await updater.install(update, replacing: app) { part in
                    Task { @MainActor in self.progress = max(self.progress, Int(part * 100)) }
                }
                // Quitting in the middle of a rebase or push would leave it half done.
                while AppModel.shared.tabs.contains(where: { $0.busy != nil }) { try await Task.sleep(for: .milliseconds(200)) }
                try Updater.openAfterQuitting(app)
                NSApp.terminate(nil)
            } catch {
                state = .available(update)
                if !Task.isCancelled { showFailure(update, error) }
            }
        }
    }

    /// Stops the download. Once the new version is in place, Grove relaunches anyway.
    func cancel() { if progress < 100 { installation?.cancel() } }

    // MARK: Dialogs

    private func showFailure(_ update: AppUpdate, _ error: Error) {
        let buttons = (error as? UpdateError)?.isUntrusted == true ? ["OK"] : ["OK", "Open Download Page"]
        ask("Couldn't update to Grove \(update.version)", error.localizedDescription, buttons) { if $0 == 1 { NSWorkspace.shared.open(update.page) } }
    }
    private func show(_ title: String, _ message: String) { ask(title, message, ["OK"]) { _ in } }

    /// In whichever window is in use, because a check can start from the menu or from Settings.
    private func ask(_ title: String, _ message: String, _ buttons: [String], then: @escaping (Int) -> Void) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        for button in buttons { alert.addButton(withTitle: button) }
        if buttons.contains("Later") { alert.buttons[1].keyEquivalent = "\u{1b}" }
        let done = { (response: NSApplication.ModalResponse) in then(response.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue) }
        if let window = NSApp.keyWindow ?? NSApp.mainWindow ?? NSApp.windows.first(where: \.isVisible) { alert.beginSheetModal(for: window, completionHandler: done) }
        else { done(alert.runModal()) }
    }
}

/// Appears next to the account button when there's a new version.
struct UpdateButton: View {
    @ObservedObject var updates: UpdateModel
    var body: some View {
        switch updates.state {
        case .available(let update):
            Button { updates.offer(update) } label: { Label("Update to \(update.version)", systemImage: "arrow.down.circle.fill") }
                .buttonStyle(.borderedProminent).controlSize(.small).padding(.trailing, 10).help("Install the new version of Grove")
        case .installing(let update):
            HStack(spacing: 6) {
                ProgressView(value: Double(updates.progress), total: 100).progressViewStyle(.linear).frame(width: 60).controlSize(.small)
                Text(updates.progress < 100 ? "Downloading \(update.version), \(updates.progress)%" : "Installing \(update.version)…").monospacedDigit()
                if updates.progress < 100 {
                    Button { updates.cancel() } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.borderless).help("Cancel the update").accessibilityLabel("Cancel the update")
                }
            }
            .foregroundStyle(Theme.secondary).padding(.trailing, 10)
        case .idle, .checking: EmptyView()
        }
    }
}

struct UpdateSettings: View {
    @ObservedObject var updates: UpdateModel
    @AppStorage(UpdateModel.automatic) private var automatic = true
    var body: some View {
        Section("Updates") {
            Toggle("Check for new versions every day", isOn: $automatic)
            LabeledContent("Grove \(updates.version ?? "development build")") {
                switch updates.state {
                case .checking: ProgressView().controlSize(.small)
                case .installing(let update): Text("Installing \(update.version), \(updates.progress)%").monospacedDigit()
                case .available(let update): Button("Update to \(update.version)…") { updates.offer(update) }
                case .idle: Button("Check Now") { updates.checkNow() }
                }
            }
        }
    }
}
