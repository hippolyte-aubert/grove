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

struct StashSheet: View {
    @ObservedObject var model: RepoModel
    @State private var message = ""
    /// nil means everything, including changes made while this is open.
    @State private var chosen: Set<String>?

    init(model: RepoModel, only: String?) {
        self.model = model
        _chosen = State(initialValue: only.map { [$0] })
    }

    /// A file with staged and unstaged changes is listed once, since both go into the stash.
    private var files: [FileChange] {
        var seen = Set<String>()
        return (model.status.staged + model.status.unstaged).filter { seen.insert($0.path).inserted }.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
    }

    var body: some View {
        let files = files, paths = Set(files.map(\.path)), new = Set(files.filter { $0.kind == .untracked }.map(\.path))
        let picked = chosen?.intersection(paths) ?? paths
        let hasConflicts = !model.status.conflicted.isEmpty
        SheetFrame(title: "Stash Changes", button: picked.count == paths.count ? "Stash All" : picked.count == 1 ? "Stash 1 File" : "Stash \(picked.count) Files",
                   enabled: !picked.isEmpty && !hasConflicts) { model.stash(message: message, paths: chosen == nil ? nil : picked) } content: {
            Field(label: "Message (optional)", text: $message)
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Toggle(isOn: Binding(get: { picked == paths }, set: { chosen = $0 ? nil : [] })) { Text("\(picked.count) of \(paths.count) files").fontWeight(.medium).monospacedDigit() }
                    Spacer()
                    if !new.isEmpty, new != paths {
                        Toggle("New files", isOn: Binding(get: { new.isSubset(of: picked) }, set: { choose($0 ? picked.union(new) : picked.subtracting(new), of: paths) }))
                    }
                }
                .padding(.horizontal, 10).frame(height: 30)
                Divider()
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(files) { file in
                            Toggle(isOn: Binding(get: { picked.contains(file.path) }, set: { choose($0 ? picked.union([file.path]) : picked.subtracting([file.path]), of: paths) })) {
                                HStack(spacing: 6) {
                                    Image(systemName: file.kind.symbol).font(.system(size: 11)).foregroundStyle(file.kind.color).frame(width: 15)
                                    Text(file.name).lineLimit(1).layoutPriority(1)
                                    Text(file.folder).foregroundStyle(Theme.secondary).lineLimit(1).truncationMode(.head)
                                    Spacer(minLength: 0)
                                }
                                .contentShape(Rectangle())
                            }
                            .help(file.path).accessibilityLabel("\(file.path), \(file.kind.label)").padding(.horizontal, 10).frame(height: 25)
                        }
                    }
                    .padding(.vertical, 4)
                }
                .frame(height: min(CGFloat(files.count) * 25 + 8, 258))
            }
            .toggleStyle(.checkbox).font(.system(size: 12))
            .background(Theme.background.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
            .overlay { RoundedRectangle(cornerRadius: 6).stroke(Theme.border) }
            if hasConflicts { Text("Resolve the conflicts first. Git can't stash while there are any.").foregroundStyle(Theme.warning).font(.system(size: 12)) }
        }
    }

    private func choose(_ picked: Set<String>, of all: Set<String>) { chosen = picked == all ? nil : picked }
}

struct RepoSheetView: View {
    let sheet: RepoSheet
    @ObservedObject var model: RepoModel
    @ObservedObject var account: AccountModel
    @State private var name = ""
    @State private var text = ""
    @State private var flag = true
    @State private var draft = false
    @State private var publishHost = Host.github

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
        case .stash(let only): StashSheet(model: model, only: only)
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
            if let host = account.hosts.contains(publishHost) ? publishHost : account.hosts.first {
                SheetFrame(title: "Publish to \(host.name)", button: "Create Repository and Push", enabled: !trimmed.isEmpty) {
                    model.publish(to: host, name: refName, description: text, isPrivate: flag)
                } content: {
                    if account.hosts.count > 1 { HostPicker(title: "Publish to", hosts: account.hosts, host: Binding(get: { host }, set: { publishHost = $0 })) }
                    Text("This repository has no remote yet. Grove will create one under \(account.user(on: host)?.login ?? "your account") and push the current branch.")
                        .foregroundStyle(Theme.secondary).fixedSize(horizontal: false, vertical: true)
                    Field(label: "Repository name", text: $name)
                    Field(label: "Description (optional)", text: $text)
                    Toggle("Private", isOn: $flag)
                    Button("Use a different remote…") { switchSheet(.addRemote) }.buttonStyle(.link)
                }
            } else {
                VStack(alignment: .leading, spacing: 14) {
                    Text("This repository has no remote yet. Sign in to publish it to GitHub or GitLab, or add another remote.")
                        .fixedSize(horizontal: false, vertical: true)
                    SignInChoice(account: account)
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
            let noun = model.project?.request ?? "Pull Request"
            SheetFrame(title: "New \(noun)", button: "Create \(noun)",
                       enabled: model.isProjectSignedIn && !trimmed.isEmpty && !baseBranches.isEmpty && pullRequestHead != nil) {
                model.createPullRequest(title: trimmed, body: text, head: pullRequestHead, base: base, draft: draft)
            } content: {
                HStack {
                    Text(pullRequestHead?.name ?? "No branch").fontWeight(.medium)
                    Image(systemName: "arrow.right")
                    Picker("Into", selection: $base) { ForEach(baseBranches, id: \.self) { Text($0) } }.labelsHidden()
                }
                if let project = model.project {
                    if !model.isProjectSignedIn { Text("Sign in to \(project.host.name) in Settings first.").foregroundStyle(Theme.warning) }
                } else {
                    Text("This repository's remote isn't on GitHub or GitLab. If it's on your own GitLab server, sign in to that server in Settings first.")
                        .foregroundStyle(Theme.warning).fixedSize(horizontal: false, vertical: true)
                }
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

    private func signedIn(_ user: RemoteUser) -> some View {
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

struct HostPicker: View {
    let title: String
    let hosts: [Host]
    @Binding var host: Host
    var body: some View { Picker(title, selection: $host) { ForEach(hosts) { Text($0.name).tag($0) } }.fixedSize() }
}

/// Sign-in for GitHub or GitLab, where either will do.
struct SignInChoice: View {
    @ObservedObject var account: AccountModel
    @State private var gitlab = false
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker("Service", selection: $gitlab) { Text("GitHub").tag(false); Text("GitLab").tag(true) }.pickerStyle(.segmented).labelsHidden()
            if gitlab { GitLabSignInView(gitlab: account.gitlab) } else { SignInView(account: account) }
        }
    }
}

/// Accounts on gitlab.com and self-hosted servers, and the form to add one.
struct GitLabSignInView: View {
    @ObservedObject var gitlab: GitLabAccounts
    @State private var address = "gitlab.com"
    @State private var clientID = ""
    @State private var groupID = ""
    @State private var token = ""
    @State private var adding = false
    @State private var showSetup = false
    @State private var showToken = false

    private var server: GitLabServer? { GitLabServer(address) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(gitlab.accounts) { row($0) }
            if let server = gitlab.signingIn {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Finish signing in to \(server.name) in your browser…").fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button("Cancel") { gitlab.cancelSignIn() }
                }
            } else if gitlab.accounts.isEmpty || adding { form }
            else { Button("Add a GitLab Server…") { address = ""; clientID = ""; groupID = ""; adding = true } }
            if let error = gitlab.error {
                Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(Theme.removed).fixedSize(horizontal: false, vertical: true)
            }
        }
        .font(.system(size: 12)).textFieldStyle(.roundedBorder)
        .onAppear { fillClientID() }
        .onChange(of: server) { fillClientID() }
        .onChange(of: gitlab.accounts) { adding = false; token = "" }
    }

    private func fillClientID() {
        guard let server else { return }
        clientID = gitlab.clientID(for: server)
        if !server.isGitLabCom { groupID = "" }
    }

    private func row(_ account: GitLabAccount) -> some View {
        HStack(spacing: 10) {
            AsyncImage(url: URL(string: account.user.avatar_url)) { $0.resizable() } placeholder: {
                Image(systemName: "person.crop.circle").resizable().foregroundStyle(Theme.secondary)
            }.frame(width: 36, height: 36).clipShape(Circle())
            VStack(alignment: .leading) {
                Text(account.user.name ?? account.user.login).fontWeight(.semibold)
                Text("@\(account.user.login) on \(account.server.name)").foregroundStyle(Theme.secondary).lineLimit(1).truncationMode(.middle)
                if account.ended { Text("Your sign-in has ended.").foregroundStyle(Theme.warning) }
            }
            Spacer()
            if account.ended {
                Button("Sign In Again") {
                    if let id = account.clientID { gitlab.signIn(to: account.server, clientID: id, groupID: account.groupID) }
                    else { address = account.server.name; adding = true; showToken = true }
                }.disabled(gitlab.signingIn != nil)
            }
            Button(account.ended ? "Remove" : "Sign Out") { gitlab.signOut(of: account.server) }
        }
    }

    @ViewBuilder private var form: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Server").fontWeight(.medium)
            TextField("Server", text: $address, prompt: Text("gitlab.example.com")).labelsHidden()
            if server == nil, !address.trimmingCharacters(in: .whitespaces).isEmpty {
                Text("Enter an address like gitlab.example.com. It has to use HTTPS.").foregroundStyle(Theme.warning)
            }
        }
        VStack(alignment: .leading, spacing: 4) {
            Text("Application ID").fontWeight(.medium)
            TextField("Application ID", text: $clientID, prompt: Text("From your administrator, or make your own below")).labelsHidden()
        }
        if server?.isGitLabCom == true {
            VStack(alignment: .leading, spacing: 4) {
                Text("Group ID for single sign-on (optional)").fontWeight(.medium)
                TextField("Group ID", text: $groupID, prompt: Text("1234567")).labelsHidden()
                Text("Only if your group on gitlab.com uses its own single sign-on. The ID is in the ⋮ menu on the group's page.")
                    .foregroundStyle(Theme.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        Button {
            if let server { gitlab.signIn(to: server, clientID: clientID.trimmingCharacters(in: .whitespaces), groupID: groupID.filter(\.isNumber)) }
        } label: { Label("Sign in with GitLab", systemImage: "person.badge.key.fill").frame(maxWidth: .infinity) }
            .buttonStyle(.borderedProminent).controlSize(.large)
            .disabled(server == nil || clientID.trimmingCharacters(in: .whitespaces).isEmpty)
        Text("Opens GitLab in your browser, where you sign in as usual, with your company's single sign-on if it has one.")
            .foregroundStyle(Theme.secondary).fixedSize(horizontal: false, vertical: true)
        DisclosureGroup("Get an application ID", isExpanded: $showSetup) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Add an application on GitLab. An administrator can add one for everybody on the server. Use these settings:")
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Text("Redirect URI:")
                    Text(GitLabSignIn.redirectURI).font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
                    Button("Copy") { copyToClipboard(GitLabSignIn.redirectURI) }.controlSize(.small)
                }
                Text("Confidential: off")
                Text("Scopes: \(GitLabSignIn.scopes.joined(separator: " and "))")
                if let server { Link("Open Applications on \(server.name)", destination: server.page("/-/user_settings/applications")).foregroundStyle(.link) }
            }
            .foregroundStyle(Theme.secondary).frame(maxWidth: .infinity, alignment: .leading).padding(.top, 8)
        }
        DisclosureGroup("Use a personal access token", isExpanded: $showToken) {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    SecureField("Token", text: $token).labelsHidden()
                    Button("Sign In") { if let server { gitlab.signIn(to: server, token: token) }; token = "" }.disabled(token.isEmpty || server == nil)
                }
                Text("Needs the api and write_repository scopes. It's stored in your keychain.").foregroundStyle(Theme.secondary)
                if let server {
                    Link("Create a token on \(server.name)", destination: server.page("/-/user_settings/personal_access_tokens?name=Grove&scopes=api,write_repository"))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading).padding(.top, 8)
        }
        if adding { Button("Cancel") { adding = false; gitlab.error = nil } }
    }
}

// MARK: - Clone

struct CloneView: View {
    @ObservedObject var app: AppModel
    @ObservedObject var account: AccountModel
    @State private var url = ""
    @State private var search = ""
    @State private var host = Host.github
    /// Why the list couldn't be loaded.
    @State private var problem: String?
    @State private var folder = URL(fileURLWithPath: UserDefaults.standard.string(forKey: "cloneFolder") ?? NSHomeDirectory())

    private var shown: Host? { account.hosts.contains(host) ? host : account.hosts.first }
    private var name: String {
        let last = url.split(whereSeparator: { $0 == "/" || $0 == ":" }).last.map(String.init) ?? ""
        return last.hasSuffix(".git") ? String(last.dropLast(4)) : last
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Clone a Repository").font(.system(size: 15, weight: .semibold))
            Field(label: "URL", prompt: "https://github.com/owner/project.git", text: $url)
            if let shown {
                HStack {
                    if account.hosts.count > 1 { HostPicker(title: "From", hosts: account.hosts, host: Binding(get: { shown }, set: { host = $0 })) }
                    TextField("Search your repositories", text: $search)
                }
                let repositories = account.repositories[shown] ?? []
                List(repositories.filter { search.isEmpty || $0.full_name.localizedCaseInsensitiveContains(search) }, id: \.clone_url,
                     selection: Binding(get: { repositories.first { $0.clone_url == url }?.clone_url }, set: { if let link = $0 { url = link } })) { repo in
                    HStack {
                        Image(systemName: repo.private ? "lock" : "book.closed").foregroundStyle(Theme.secondary).frame(width: 16)
                        Text(repo.full_name)
                        Text(repo.description ?? "").foregroundStyle(Theme.secondary).lineLimit(1)
                    }
                }
                .frame(height: 230)
                .overlay { if account.loadingRepositories, repositories.isEmpty { ProgressView() } }
                if let problem {
                    Label("Couldn't load your repositories. \(problem)", systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(Theme.warning).fixedSize(horizontal: false, vertical: true)
                }
            } else { SignInChoice(account: account) }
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
        .task(id: shown) { problem = nil; if let shown { problem = await account.loadRepositories(on: shown) } }
        .alert("Couldn't clone", isPresented: Binding(get: { app.error != nil }, set: { if !$0 { app.error = nil } })) {
            if let page = app.signOnPage { Button("Open Sign-In Page") { NSWorkspace.shared.open(page) } }
            Button("OK") {}
        } message: { Text(app.error ?? "") }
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
            Section("GitLab") { GitLabSignInView(gitlab: account.gitlab) }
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
            UpdateSettings(updates: .shared)
        }
        .formStyle(.grouped).frame(width: 520, height: 580)
        .task {
            name = await GitRepository.globalConfig("user.name")
            email = await GitRepository.globalConfig("user.email")
            saved = (name, email)
        }
    }
}
