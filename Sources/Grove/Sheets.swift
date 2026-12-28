import GroveCore
import SwiftUI

struct SheetFrame<Content: View>: View {
    let title: String
    let button: String
    var enabled = true
    let action: () -> Void
    @ViewBuilder var content: Content
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title).font(.system(size: 15, weight: .semibold))
            content
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(button) { dismiss(); action() }.keyboardShortcut(.defaultAction).disabled(!enabled)
            }
        }
        .textFieldStyle(.roundedBorder).padding(20).frame(width: 440)
    }
}

struct Field: View {
    let label: String
    var prompt = ""
    @Binding var text: String
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.system(size: 12, weight: .medium))
            TextField(label, text: $text, prompt: Text(prompt)).labelsHidden()
        }
    }
}

struct RepoSheetView: View {
    let sheet: RepoSheet
    @ObservedObject var model: RepoModel
    @ObservedObject var account: AccountModel
    @State private var name = ""
    @State private var text = ""
    @State private var flag = true
    @State private var draft = false

    private var trimmed: String { name.trimmingCharacters(in: .whitespaces) }
    /// Spaces aren't allowed in branch names; dashes are what people mean.
    private var refName: String { trimmed.replacingOccurrences(of: " ", with: "-") }

    var body: some View {
        content.onAppear {
            switch sheet {
            case .renameBranch(let ref): name = ref.name
            case .addRemote: name = model.remotes.isEmpty ? "origin" : ""
            case .editRemote(let remote): text = remote.url
            case .publish: name = model.name.replacingOccurrences(of: " ", with: "-")
            case .pullRequest(let head, let suggested):
                let sha = head?.sha ?? model.status.headSha
                name = model.commits.first { $0.sha == sha }?.subject ?? ""
                base = suggested ?? defaultBase
            default: break
            }
        }
    }

    @State private var base = "main"
    private var baseBranches: [String] {
        guard let remote = model.defaultRemote else { return [] }
        return model.refs.filter { $0.kind == .remote && $0.name.hasPrefix(remote + "/") }.map { String($0.name.dropFirst(remote.count + 1)) }
            .filter { $0 != pullRequestHead?.name }
    }
    private var pullRequestHead: Ref? {
        if case .pullRequest(let head?, _) = sheet { head } else { model.headBranch }
    }
    private var defaultBase: String { ["main", "master", "develop"].first(where: baseBranches.contains) ?? baseBranches.first ?? "main" }

    @ViewBuilder private var content: some View {
        switch sheet {
        case .createBranch(let sha):
            SheetFrame(title: "New Branch", button: "Create Branch", enabled: !trimmed.isEmpty) {
                model.createBranch(refName, at: sha, checkout: flag)
            } content: {
                Field(label: "Name", prompt: "feature/login", text: $name)
                if refName != trimmed { Text("Will be created as \(refName)").font(.system(size: 11)).foregroundStyle(Theme.secondary) }
                Toggle("Check out after creating", isOn: $flag)
                Text("Starts from \(sha.map { String($0.prefix(7)) } ?? model.status.branch ?? "the current commit").").foregroundStyle(Theme.secondary)
            }
        case .renameBranch(let ref):
            SheetFrame(title: "Rename \(ref.name)", button: "Rename", enabled: !trimmed.isEmpty && trimmed != ref.name) { model.rename(ref, to: refName) } content: {
                Field(label: "New name", text: $name)
                if ref.upstream != nil { Text("The branch on the remote keeps its old name.").foregroundStyle(Theme.secondary) }
            }
        case .createTag(let sha):
            SheetFrame(title: "New Tag at \(sha.prefix(7))", button: "Create Tag", enabled: !trimmed.isEmpty) { model.createTag(refName, at: sha, message: text) } content: {
                Field(label: "Name", prompt: "v1.0.0", text: $name)
                Field(label: "Message (optional)", text: $text)
            }
        case .stash:
            SheetFrame(title: "Stash Changes", button: "Stash", enabled: !model.status.isClean) { model.stash(message: text, includeUntracked: flag) } content: {
                Field(label: "Message (optional)", text: $text)
                Toggle("Include new files", isOn: $flag)
            }
        case .addRemote:
            SheetFrame(title: "Add Remote", button: "Add Remote", enabled: !trimmed.isEmpty && !text.isEmpty) { model.addRemote(trimmed, url: text) } content: {
                Field(label: "Name", text: $name)
                Field(label: "URL", prompt: "https://github.com/owner/project.git", text: $text)
            }
        case .editRemote(let remote):
            SheetFrame(title: "Edit \(remote.name)", button: "Save", enabled: !text.isEmpty) { model.setURL(text, for: remote) } content: {
                Field(label: "URL", text: $text)
            }
        case .publish:
            if account.isSignedIn {
                SheetFrame(title: "Publish to GitHub", button: "Create Repository and Push", enabled: !trimmed.isEmpty) {
                    model.publish(name: refName, description: text, isPrivate: flag)
                } content: {
                    Text("This repository has no remote yet. Grove will create one under \(account.user?.login ?? "your account") and push the current branch.")
                        .foregroundStyle(Theme.secondary).fixedSize(horizontal: false, vertical: true)
                    Field(label: "Repository name", text: $name)
                    Field(label: "Description (optional)", text: $text)
                    Toggle("Private", isOn: $flag)
                    Button("Use a different remote…") { switchSheet(.addRemote) }.buttonStyle(.link)
                }
            } else {
                VStack(alignment: .leading, spacing: 14) {
                    Text("This repository has no remote yet. Sign in to publish it to GitHub, or add another remote.")
                        .fixedSize(horizontal: false, vertical: true)
                    SignInView(account: account)
                    HStack {
                        Button("Add Remote…") { switchSheet(.addRemote) }
                        Spacer()
                        Button("Cancel") { model.sheet = nil }.keyboardShortcut(.cancelAction)
                    }
                }.padding(20).frame(width: 440)
            }
        case .rebase(let plan): RebaseView(model: model, plan: plan)
        case .history: UndoHistoryView(model: model)
        case .createWorktree(let branch, let sha): NewWorktreeView(model: model, branch: branch, sha: sha)
        case .pullRequest:
            SheetFrame(title: "New Pull Request", button: "Create Pull Request",
                       enabled: account.isSignedIn && !trimmed.isEmpty && !baseBranches.isEmpty && pullRequestHead != nil) {
                model.createPullRequest(title: trimmed, body: text, head: pullRequestHead, base: base, draft: draft)
            } content: {
                HStack {
                    Text(pullRequestHead?.name ?? "No branch").fontWeight(.medium)
                    Image(systemName: "arrow.right")
                    Picker("Into", selection: $base) { ForEach(baseBranches, id: \.self) { Text($0) } }.labelsHidden()
                }
                if !account.isSignedIn { Text("Sign in to GitHub in Settings first.").foregroundStyle(Theme.warning) }
                Field(label: "Title", text: $name)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Description").font(.system(size: 12, weight: .medium))
                    TextEditor(text: $text).font(.system(size: 13)).frame(height: 120).overlay { RoundedRectangle(cornerRadius: 5).stroke(Theme.border) }
                }
                Toggle("Create as draft", isOn: $draft)
                Text("Unpushed commits on this branch are pushed first.").foregroundStyle(Theme.secondary)
            }
        }
    }

    private func switchSheet(_ next: RepoSheet) {
        model.sheet = nil
        Task { try? await Task.sleep(for: .milliseconds(350)); model.sheet = next }
    }
}

// MARK: - Sign-in

struct SignInView: View {
    @ObservedObject var account: AccountModel
    @AppStorage("githubClientID") private var clientID = ""
    @State private var token = ""
    @State private var showOther = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let user = account.user { signedIn(user) }
            else {
                switch account.phase {
                case .idle: options
                case .working: HStack { ProgressView().controlSize(.small); Text("Contacting GitHub…"); Spacer(); Button("Cancel") { account.cancelSignIn() } }
                case .waiting(let code, let url): waiting(code, url)
                }
            }
            if let error = account.error {
                Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(Theme.removed).fixedSize(horizontal: false, vertical: true)
            }
        }
        .font(.system(size: 12)).textFieldStyle(.roundedBorder)
    }

    private func signedIn(_ user: GitHubUser) -> some View {
        HStack(spacing: 10) {
            AsyncImage(url: URL(string: user.avatar_url)) { $0.resizable() } placeholder: { Theme.border }.frame(width: 36, height: 36).clipShape(Circle())
            VStack(alignment: .leading) {
                Text(user.name ?? user.login).fontWeight(.semibold)
                Text("@\(user.login)" + (account.method == .cli ? ", through the GitHub CLI" : "")).foregroundStyle(Theme.secondary)
            }
            Spacer()
            Button("Sign Out") { account.signOut() }
        }
    }

    @ViewBuilder private var options: some View {
        if !account.clientID.isEmpty { primary("Sign in with GitHub") { account.signInWithBrowser() } }
        else if account.hasCLI { primary("Sign in with GitHub") { account.signInWithCLI() } }
        DisclosureGroup("Other ways to sign in", isExpanded: $showOther) {
            VStack(alignment: .leading, spacing: 12) {
                if account.hasCLI, !account.clientID.isEmpty { Button("Use GitHub CLI account") { account.signInWithCLI() } }
                VStack(alignment: .leading, spacing: 4) {
                    Text("Personal access token").fontWeight(.medium)
                    HStack {
                        SecureField("Token", text: $token).labelsHidden()
                        Button("Sign In") { account.signIn(token: token); token = "" }.disabled(token.isEmpty)
                    }
                    Text("Needs repo and workflow access. It's stored in your keychain.").foregroundStyle(Theme.secondary)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text("OAuth app client ID").fontWeight(.medium)
                    TextField("Client ID", text: $clientID, prompt: Text("Ov23li…")).labelsHidden()
                    Text("Lets Grove sign in through your browser without the GitHub CLI. Create an OAuth app on GitHub with device flow turned on.")
                        .foregroundStyle(Theme.secondary).fixedSize(horizontal: false, vertical: true)
                    Link("Create an OAuth app", destination: URL(string: "https://github.com/settings/applications/new")!)
                }
            }
            .padding(.top, 10)
        }
        .onAppear { if account.clientID.isEmpty, !account.hasCLI { showOther = true } }
    }

    private func primary(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Label(title, systemImage: "person.badge.key.fill").frame(maxWidth: .infinity) }
            .buttonStyle(.borderedProminent).controlSize(.large)
    }

    private func waiting(_ code: String, _ url: URL) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Enter this code on GitHub:")
            Text(code).font(.system(size: 26, weight: .bold, design: .monospaced)).textSelection(.enabled)
            HStack {
                Button("Copy Code and Open GitHub") { copyToClipboard(code); NSWorkspace.shared.open(url) }.buttonStyle(.borderedProminent)
                Button("Cancel") { account.cancelSignIn() }
            }
            HStack(spacing: 6) { ProgressView().controlSize(.mini); Text("Waiting for you to approve it…").foregroundStyle(Theme.secondary) }
        }
    }
}

// MARK: - Clone

struct CloneView: View {
    @ObservedObject var app: AppModel
    @ObservedObject var account: AccountModel
    @State private var url = ""
    @State private var search = ""
    @State private var folder = URL(fileURLWithPath: UserDefaults.standard.string(forKey: "cloneFolder") ?? NSHomeDirectory())

    private var name: String {
        let last = url.split(whereSeparator: { $0 == "/" || $0 == ":" }).last.map(String.init) ?? ""
        return last.hasSuffix(".git") ? String(last.dropLast(4)) : last
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Clone a Repository").font(.system(size: 15, weight: .semibold))
            Field(label: "URL", prompt: "https://github.com/owner/project.git", text: $url)
            if account.isSignedIn {
                TextField("Search your repositories", text: $search)
                List(account.repositories.filter { search.isEmpty || $0.full_name.localizedCaseInsensitiveContains(search) },
                     selection: Binding(get: { account.repositories.first { $0.clone_url == url }?.id },
                                        set: { id in if let r = account.repositories.first(where: { $0.id == id }) { url = r.clone_url } })) { repo in
                    HStack {
                        Image(systemName: repo.private ? "lock" : "book.closed").foregroundStyle(Theme.secondary).frame(width: 16)
                        Text(repo.full_name)
                        Text(repo.description ?? "").foregroundStyle(Theme.secondary).lineLimit(1)
                    }.tag(repo.id)
                }
                .frame(height: 230)
                .overlay { if account.loadingRepositories, account.repositories.isEmpty { ProgressView() } }
            } else { SignInView(account: account) }
            HStack {
                Text("Into").fontWeight(.medium)
                Text(folder.appendingPathComponent(name).path).foregroundStyle(Theme.secondary).lineLimit(1).truncationMode(.head)
                Spacer()
                Button("Choose…") {
                    if let f = app.chooseFolder("Choose", canCreate: true) { folder = f; UserDefaults.standard.set(f.path, forKey: "cloneFolder") }
                }
            }
            HStack {
                if let status = app.cloning { ProgressView().controlSize(.small); Text(status).foregroundStyle(Theme.secondary).lineLimit(1) }
                Spacer()
                Button("Cancel") { if app.cloning != nil { app.cancelClone() } else { app.showClone = false } }.keyboardShortcut(.cancelAction)
                Button("Clone") { app.clone(url.trimmingCharacters(in: .whitespaces), into: folder, name: name) }
                    .keyboardShortcut(.defaultAction).disabled(name.isEmpty || app.cloning != nil)
            }
        }
        .textFieldStyle(.roundedBorder).font(.system(size: 12)).padding(20).frame(width: 560)
        .task(id: account.user) { if account.isSignedIn { await account.loadRepositories() } }
        .alert("Couldn't clone", isPresented: Binding(get: { app.error != nil }, set: { if !$0 { app.error = nil } })) { Button("OK") {} } message: { Text(app.error ?? "") }
    }
}

// MARK: - Settings

struct SettingsView: View {
    @ObservedObject var account: AccountModel
    @AppStorage("autoFetchMinutes") private var autoFetch = 5
    @AppStorage("pullMode") private var pullMode = PullMode.fastForward.rawValue
    @AppStorage("appearance") private var appearance = "system"
    @State private var name = ""
    @State private var email = ""
    @State private var saved = ("", "")
    @State private var error: String?

    var body: some View {
        Form {
            Section("GitHub") { SignInView(account: account) }
            Section("Commit author") {
                TextField("Name", text: $name)
                TextField("Email", text: $email)
                HStack {
                    if let error { Text(error).foregroundStyle(Theme.removed) }
                    Spacer()
                    Button("Save to Git Config") {
                        Task {
                            do {
                                try await GitRepository.setGlobalConfig("user.name", name)
                                try await GitRepository.setGlobalConfig("user.email", email)
                                saved = (name, email)
                                error = nil
                            } catch { self.error = error.localizedDescription }
                        }
                    }.disabled(name.isEmpty || email.isEmpty || saved == (name, email))
                }
            }
            Section("Syncing") {
                Picker("When pulling", selection: $pullMode) {
                    Text("Fast-forward only, ask if diverged").tag(PullMode.fastForward.rawValue)
                    Text("Merge").tag(PullMode.merge.rawValue)
                    Text("Rebase").tag(PullMode.rebase.rawValue)
                }
                Picker("Fetch automatically", selection: $autoFetch) {
                    Text("Never").tag(0); Text("Every minute").tag(1); Text("Every 5 minutes").tag(5); Text("Every 15 minutes").tag(15)
                }
            }
            Section("Appearance") {
                Picker("Theme", selection: $appearance) { Text("Match system").tag("system"); Text("Dark").tag("dark"); Text("Light").tag("light") }
            }
        }
        .formStyle(.grouped).frame(width: 520, height: 580)
        .task {
            name = await GitRepository.globalConfig("user.name")
            email = await GitRepository.globalConfig("user.email")
            saved = (name, email)
        }
    }
}
