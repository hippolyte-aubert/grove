import GroveCore
import SwiftUI

@main
struct GroveApp: App {
    @StateObject private var app = AppModel.shared
    @AppStorage("appearance") private var appearance = "system"

    var body: some Scene {
        Window("Grove", id: "main") {
            RootView(app: app, account: app.account)
                .frame(minWidth: 980, minHeight: 600)
                .onAppear { applyAppearance() }
                .onChange(of: appearance) { applyAppearance() }
                .task {
                    UpdateModel.shared.start()
                    await app.restore()
                    #if DEBUG
                    await UICheck.runIfRequested()
                    #endif
                }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1380, height: 860)
        .commands {
            CommandGroup(after: .appInfo) { Button("Check for Updates…") { UpdateModel.shared.checkNow() } }
            CommandGroup(replacing: .newItem) { FileCommands(app: app) }
            CommandMenu("Repository") { RepositoryCommands(app: app) }
        }
        Settings { SettingsView(account: app.account).tint(Theme.accent).glassButtons() }
    }

    private func applyAppearance() {
        NSApp.appearance = appearance == "dark" ? NSAppearance(named: .darkAqua) : appearance == "light" ? NSAppearance(named: .aqua) : nil
    }
}

// These are never disabled. macOS caches an item's disabled state until its menu is opened,
// which would swallow keyboard shortcuts after launch. Without a repository they do nothing.
struct FileCommands: View {
    @ObservedObject var app: AppModel
    var body: some View {
        Button("Open Repository…") { app.openPanel() }.keyboardShortcut("o")
        Button("Clone Repository…") { app.showClone = true }.keyboardShortcut("n", modifiers: [.command, .shift])
        Button("Create Repository…") { app.createPanel() }.keyboardShortcut("n")
        Divider()
        Button("Close Tab") {
            // ⌘W in the Settings window closes that window, not a repository behind it.
            if let window = NSApp.keyWindow, window.identifier?.rawValue.contains("Settings") == true { window.performClose(nil) }
            else if let tab = app.active { app.close(tab) }
        }.keyboardShortcut("w")
    }
}

struct RepositoryCommands: View {
    @ObservedObject var app: AppModel
    var body: some View {
        Group {
            Button("Refresh") { if let r = app.active { Task { await r.refresh() } } }.keyboardShortcut("r")
            Button("Fetch") { app.active?.fetch() }.keyboardShortcut("f", modifiers: [.command, .shift])
            Button("Pull") { app.active?.pull() }.keyboardShortcut("l", modifiers: [.command, .shift])
            Button("Push") { app.active?.push() }.keyboardShortcut("p", modifiers: [.command, .shift])
            Divider()
            Button("New Branch…") { app.active?.sheet = .createBranch(at: nil) }.keyboardShortcut("b")
            Button("New Worktree…") { app.active?.sheet = .createWorktree() }.keyboardShortcut("b", modifiers: [.command, .shift])
            Button("Stash Changes…") { app.active?.sheet = .stash() }
            Button("Stage All Changes") { app.active?.stageAll() }.keyboardShortcut("a", modifiers: [.command, .shift])
            Button("Undo Last Commit…") { app.active?.undoLastCommit() }
            Button("Undo History…") { app.active?.sheet = .history }.keyboardShortcut("z", modifiers: [.command, .option])
            Button("Interactive Rebase…") { app.active?.planRebaseFromSelection() }.keyboardShortcut("r", modifiers: [.command, .option])
            Button("New \(app.active?.project?.request ?? "Pull Request")…") { app.active?.sheet = .pullRequest() }
            Divider()
            Button("Show in Finder") { if let r = app.active { NSWorkspace.shared.open(r.git.root) } }
            Button("Open in Terminal") {
                if let r = app.active { openInTerminal(r.git.root) }
            }
        }
    }
}

struct RootView: View {
    @ObservedObject var app: AppModel
    @ObservedObject var account: AccountModel

    var body: some View {
        VStack(spacing: 0) {
            tabStrip
            // Every open repository keeps its own view, so switching tabs loses nothing.
            ZStack {
                ForEach(app.tabs) { tab in
                    let active = tab.id == app.activeID
                    if active { RepoView(model: tab, account: account) }
                }
                if app.active == nil { StartView(app: app, account: account) }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .ignoresSafeArea(.container, edges: .top)
        .background(Theme.background).foregroundStyle(Theme.text).tint(Theme.accent).glassButtons()
        .sheet(isPresented: $app.showClone) { CloneView(app: app, account: account).glassButtons() }
        .alert("That didn't work", isPresented: Binding(get: { app.error != nil && !app.showClone }, set: { if !$0 { app.error = nil } })) {
            Button("OK") {}
        } message: { Text(app.error ?? "") }
        .dropDestination(for: URL.self) { urls, _ in
            for url in urls where url.hasDirectoryPath { Task { await app.openRepository(url) } }
            return urls.contains(where: \.hasDirectoryPath)
        }
    }

    private var tabStrip: some View {
        HStack(spacing: 2) {
            Color.clear.frame(width: 72)
            ForEach(app.tabs) { tab in
                TabButton(title: tab.name, active: tab.id == app.activeID, select: { app.activeID = tab.id }, close: { app.close(tab) })
            }
            Button { app.activeID = nil } label: { Image(systemName: "plus").frame(width: 26, height: 26).contentShape(Rectangle()) }
                .buttonStyle(.borderless).help("Open another repository").accessibilityLabel("Open another repository")
            WindowDragArea()
            UpdateButton(updates: .shared)
            SettingsLink {
                HStack(spacing: 6) {
                    if let user = account.hosts.first.flatMap(account.user(on:)) {
                        AsyncImage(url: URL(string: user.avatar_url)) { $0.resizable() } placeholder: {
                            Image(systemName: "person.crop.circle").resizable().foregroundStyle(Theme.secondary)
                        }.frame(width: 20, height: 20).clipShape(Circle())
                        Text(user.login)
                    } else { Image(systemName: "person.crop.circle"); Text("Sign in") }
                }.contentShape(Rectangle())
            }
            .buttonStyle(.plain).padding(.trailing, 14).help("Account and settings")
        }
        .font(.system(size: 12)).frame(height: 38).background(Theme.chrome)
    }
}

struct TabButton: View {
    let title: String
    let active: Bool
    let select: () -> Void
    let close: () -> Void
    @State private var hovering = false
    var body: some View {
        HStack(spacing: 6) {
            Button(action: select) { Text(title).lineLimit(1).frame(maxHeight: .infinity).contentShape(Rectangle()) }.buttonStyle(.plain)
            Button(action: close) { Image(systemName: "xmark").font(.system(size: 8, weight: .bold)) }
                .buttonStyle(.borderless).opacity(hovering || active ? 1 : 0).accessibilityLabel("Close \(title)")
        }
        .fontWeight(active ? .semibold : .regular).foregroundStyle(active ? Theme.text : Theme.secondary)
        .padding(.horizontal, 12).frame(height: 27).frame(maxWidth: 200)
        .background(hovering && !active ? Theme.border.opacity(0.4) : .clear, in: Capsule())
        .glassSurface(13.5, isActive: active)
        .frame(maxHeight: .infinity).fixedSize(horizontal: true, vertical: false)
        .onHover { hovering = $0 }
    }
}

/// The empty part of the tab strip moves the window, like a title bar.
struct WindowDragArea: NSViewRepresentable {
    final class DragView: NSView {
        override var mouseDownCanMoveWindow: Bool { true }
        override func mouseDown(with event: NSEvent) {
            if event.clickCount == 2 { window?.performZoom(nil) } else { window?.performDrag(with: event) }
        }
    }
    func makeNSView(context: Context) -> NSView { DragView() }
    func updateNSView(_ view: NSView, context: Context) {}
}

struct StartView: View {
    @ObservedObject var app: AppModel
    @ObservedObject var account: AccountModel

    var body: some View {
        HStack(alignment: .top, spacing: 56) {
            VStack(alignment: .leading, spacing: 10) {
                Text("Grove").font(.system(size: 30, weight: .bold))
                Text("Open a repository to see its history.").foregroundStyle(Theme.secondary).padding(.bottom, 10)
                action("Open", "folder", "A repository on this Mac") { app.openPanel() }
                action("Clone", "square.and.arrow.down.on.square", "From GitHub, GitLab or any URL") { app.showClone = true }
                action("Create", "plus.rectangle.on.folder", "Start a new repository") { app.createPanel() }
                Divider().padding(.vertical, 10)
                SignInView(account: account)
                SettingsLink { Text(account.gitlab.accounts.isEmpty ? "Sign in to GitLab…" : "GitLab Accounts…") }.padding(.top, 4)
            }
            .frame(width: 320)
            VStack(alignment: .leading, spacing: 6) {
                Text("Recent").fontWeight(.semibold).padding(.bottom, 4)
                if app.recents.isEmpty { Text("Repositories you open will be listed here.").foregroundStyle(Theme.secondary) }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(app.recents, id: \.self) { path in
                            Button { Task { await app.openRepository(URL(fileURLWithPath: path)) } } label: {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text((path as NSString).lastPathComponent).fontWeight(.medium)
                                    Text((path as NSString).abbreviatingWithTildeInPath).font(.system(size: 11)).foregroundStyle(Theme.secondary).lineLimit(1).truncationMode(.middle)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 6).contentShape(Rectangle())
                            }
                            .buttonStyle(.plain).contextMenu { Button("Remove from List") { app.forget(path) } }
                        }
                    }
                }
            }
            .frame(width: 380)
        }
        .font(.system(size: 13)).padding(.top, 90).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private func action(_ title: String, _ icon: String, _ detail: String, run: @escaping () -> Void) -> some View {
        Button(action: run) {
            HStack(spacing: 12) {
                Image(systemName: icon).font(.system(size: 16)).foregroundStyle(Theme.accent).frame(width: 24)
                VStack(alignment: .leading, spacing: 1) { Text(title).fontWeight(.semibold); Text(detail).font(.system(size: 11)).foregroundStyle(Theme.secondary) }
                Spacer()
            }
            .padding(10).background(Theme.panel, in: RoundedRectangle(cornerRadius: 12))
            .overlay { RoundedRectangle(cornerRadius: 12).stroke(Theme.border) }.contentShape(Rectangle())
        }.buttonStyle(.plain)
    }
}
