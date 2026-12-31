import GroveCore
import SwiftUI

struct PaneHeader<Trailing: View>: View {
    @ObservedObject var model: RepoModel
    let icon: String
    let title: String
    var subtitle = ""
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: icon).foregroundStyle(Theme.secondary)
            Text((title as NSString).lastPathComponent).fontWeight(.semibold).lineLimit(1)
            Text(subtitle.isEmpty ? (title as NSString).deletingLastPathComponent : subtitle)
                .foregroundStyle(Theme.secondary).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 12)
            trailing
            Button { model.center = .graph } label: { Image(systemName: "xmark") }
                .buttonStyle(.borderless).keyboardShortcut(.cancelAction).help("Back to the graph (Esc)")
                .accessibilityLabel("Close")
        }
        .font(.system(size: 12))
        .padding(.horizontal, 12).frame(height: 38)
        .background(Theme.panel)
        .overlay(alignment: .bottom) { Theme.border.frame(height: 1) }
    }
}

struct Placeholder: View {
    let icon: String
    let title: String
    var message = ""
    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: icon).font(.system(size: 26)).foregroundStyle(Theme.secondary)
            Text(title).font(.system(size: 14, weight: .semibold))
            if !message.isEmpty { Text(message).foregroundStyle(Theme.secondary).multilineTextAlignment(.center).frame(maxWidth: 340) }
        }
        .padding(24).frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct DiffView: View {
    @ObservedObject var model: RepoModel
    let target: DiffTarget
    @AppStorage("splitDiff") private var split = false
    @AppStorage(RepoModel.hidesWhitespace) private var hidesWhitespace = false
    @AppStorage("pictureMode") private var pictureMode = PictureMode.sideBySide
    /// For files that are both a picture and text.
    @AppStorage("picturesAsText") private var picturesAsText = false
    @State private var showLarge = false

    /// Only the open folder's changes can be staged or discarded from here.
    private var isWorking: Bool { target.source == .staged || target.source == .unstaged }
    /// Hiding whitespace leaves nothing exact to build a patch from.
    private var canPickLines: Bool { isWorking && model.diff?.ignoresWhitespace != true }
    private var pictures: PicturePair? { picturesAsText && PicturePair.isText(target.file.path) ? nil : model.pictures }
    private var subtitle: String {
        switch target.source {
        case .worktree(let path, _), .comparison(let path, _): "in " + (path as NSString).lastPathComponent
        default: ""
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            PaneHeader(model: model, icon: target.file.kind.symbol, title: target.file.path, subtitle: subtitle) {
                if let diff = model.diff, !diff.isBinary, pictures == nil {
                    Text("+\(diff.additions)").foregroundStyle(Theme.added).monospacedDigit()
                    Text("−\(diff.deletions)").foregroundStyle(Theme.removed).monospacedDigit()
                }
                if !model.selectedLines.isEmpty { lineButtons }
                viewOptions
                fileButton
            }
            if model.diff?.ignoresWhitespace == true, pictures == nil { whitespaceNote }
            content
        }
        .background(Theme.background)
        // Also runs when coming back to this tab, where the setting may have changed in the meantime.
        .task(id: hidesWhitespace) { if model.diff != nil { model.whitespaceSettingChanged() } }
    }

    @ViewBuilder private var viewOptions: some View {
        if model.pictures != nil, PicturePair.isText(target.file.path) {
            Picker("Show as", selection: $picturesAsText) { Text("Picture").tag(false); Text("Text").tag(true) }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
        }
        if let pictures {
            if case .picture = pictures.old, case .picture = pictures.new, !pictures.isSame {
                Picker("Compare", selection: $pictureMode) { ForEach(PictureMode.allCases, id: \.self) { Text($0.rawValue) } }
                    .labelsHidden().fixedSize().help("How to compare the two versions")
            }
        } else if model.diff?.isBinary != true {
            whitespaceButton
            Picker("Layout", selection: $split) {
                Text("Inline").tag(false)
                Text("Split").tag(true)
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize()
        }
    }

    @ViewBuilder private var whitespaceButton: some View {
        let button = Button { hidesWhitespace.toggle() } label: { Image(systemName: "space") }
            .help(hidesWhitespace ? "Show whitespace changes" : "Hide whitespace changes")
            .accessibilityLabel("Hide whitespace changes").accessibilityAddTraits(hidesWhitespace ? .isSelected : [])
        if hidesWhitespace { button.prominentButton() } else { button }
    }

    private var whitespaceNote: some View {
        HStack(spacing: 8) {
            Text("Whitespace changes are hidden." + (target.source == .staged ? " Unstage File includes them." : isWorking ? " Stage File includes them." : ""))
            Button(isWorking ? "Show Them to Pick Lines" : "Show Them") { hidesWhitespace = false }.controlSize(.small)
            Spacer()
        }
        .font(.system(size: 12)).foregroundStyle(Theme.secondary).padding(.horizontal, 12).frame(height: 30)
        .background(Theme.panel).overlay(alignment: .bottom) { Theme.border.frame(height: 1) }
    }

    @ViewBuilder private var lineButtons: some View {
        let count = model.selectedLines.count
        let noun = count == 1 ? "1 Line" : "\(count) Lines"
        if target.source == .staged {
            Button("Unstage \(noun)") { model.applyLines(.unstage, model.selectedLines) }
        } else {
            Button("Discard \(noun)…") { model.applyLines(.discard, model.selectedLines) }
            Button("Stage \(noun)") { model.applyLines(.stage, model.selectedLines) }.prominentButton()
        }
    }

    @ViewBuilder private var fileButton: some View {
        if model.selectedLines.isEmpty {
            switch target.source {
            case .staged: Button("Unstage File") { model.unstage([target.file]) }
            case .unstaged: Button("Stage File") { model.stage([target.file]) }
            default: EmptyView()
            }
        }
    }

    @ViewBuilder private var content: some View {
        if let diff = model.diff {
            if let pictures {
                PictureDiffView(pair: pictures, mode: pictureMode)
            } else if diff.isBinary {
                Placeholder(icon: "doc", title: "Binary file", message: "There's no text to compare.")
            } else if diff.hasOnlyWhitespaceChanges {
                Placeholder(icon: "space", title: "Only whitespace changed", message: "Spaces, tabs or line endings are different.")
            } else if diff.hunks.isEmpty {
                Placeholder(icon: "equal.circle", title: "No text changes", message: "The file is empty, or only its name or permissions changed.")
            } else if diff.lineCount > 20_000 && !showLarge {
                VStack {
                    Placeholder(icon: "doc.text", title: "Large change", message: "\(diff.lineCount) lines. Showing it may be slow.")
                    Button("Show Anyway") { showLarge = true }.padding(.bottom, 40)
                }
            } else { lines(diff) }
        } else { ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity) }
    }

    private func lines(_ diff: FileDiff) -> some View {
        GeometryReader { proxy in
            let longest = CGFloat(diff.hunks.lazy.flatMap(\.lines).map { DiffText.display($0).count }.max() ?? 0) * Theme.monoAdvance
            // Side by side, each half gets half the pane and wraps, so both versions stay in view.
            ScrollView(split ? .vertical : [.vertical, .horizontal]) {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(diff.hunks) { hunk in
                        hunkHeader(hunk)
                        if split {
                            ForEach(SplitRow.rows(hunk.lines)) { row in
                                HStack(spacing: 0) {
                                    side(row.left, old: true)
                                    Theme.border.frame(width: 1)
                                    side(row.right, old: false)
                                }
                                .fixedSize(horizontal: false, vertical: true)
                            }
                        } else {
                            ForEach(hunk.lines) { inline($0) }
                        }
                    }
                }
                .frame(width: split ? nil : max(proxy.size.width, longest + 130), alignment: .leading)
                .frame(minHeight: proxy.size.height, alignment: .top)
            }
            .id(split)  // so a sideways scroll doesn't carry over
        }
    }

    private func hunkHeader(_ hunk: DiffHunk) -> some View {
        let all = Set(hunk.lines.filter { $0.kind != .context }.map(\.id))
        return HStack(spacing: 10) {
            if canPickLines {
                if target.source == .staged {
                    Button("Unstage Hunk") { model.applyLines(.unstage, all) }
                } else {
                    Button("Stage Hunk") { model.applyLines(.stage, all) }
                    Button("Discard Hunk…") { model.applyLines(.discard, all) }
                }
            }
            Text(hunk.header).font(Theme.mono).foregroundStyle(Theme.secondary).lineLimit(1)
            Spacer(minLength: 0)
        }
        .controlSize(.small).padding(.horizontal, 10).frame(height: 30)
        .background(Theme.panel)
    }

    private func toggle(_ line: DiffLine) {
        guard canPickLines, line.kind != .context else { return }
        if model.selectedLines.remove(line.id) == nil { model.selectedLines.insert(line.id) }
    }

    /// Changed lines in the working copy are buttons that pick lines to stage.
    @ViewBuilder private func selectable<V: View>(_ line: DiffLine, @ViewBuilder _ row: () -> V) -> some View {
        if canPickLines, line.kind != .context {
            Button { toggle(line) } label: { row().contentShape(Rectangle()) }.buttonStyle(.plain).help("Click to select this line")
        } else { row() }
    }

    private func inline(_ line: DiffLine) -> some View {
        let selected = model.selectedLines.contains(line.id)
        return selectable(line) { HStack(spacing: 0) {
            number(line.oldNumber)
            number(line.newNumber)
            DiffText(line: line, spans: model.syntax[line.id])
        }
        .frame(maxWidth: .infinity, minHeight: 18, alignment: .leading)
        .background(background(line.kind, selected))
        .overlay(alignment: .leading) { if selected { Theme.accent.frame(width: 3) } } }
    }

    @ViewBuilder private func side(_ line: DiffLine?, old: Bool) -> some View {
        if let line {
            let selected = model.selectedLines.contains(line.id)
            selectable(line) { HStack(alignment: .firstTextBaseline, spacing: 0) {
                number(old ? line.oldNumber : line.newNumber)
                DiffText(line: line, spans: model.syntax[line.id], wraps: true)
            }
            .padding(.vertical, 1.5)
            .frame(maxWidth: .infinity, minHeight: 18, maxHeight: .infinity, alignment: .topLeading)
            .background(background(line.kind, selected))
            .overlay(alignment: .leading) { if selected { Theme.accent.frame(width: 3) } } }
        } else { Theme.panel.opacity(0.6).frame(maxWidth: .infinity, minHeight: 18, maxHeight: .infinity) }
    }

    private func number(_ n: Int?) -> some View {
        Text(n.map(String.init) ?? "").font(.system(size: 11, design: .monospaced)).foregroundStyle(Theme.secondary.opacity(0.8))
            .frame(width: 46, alignment: .trailing).padding(.trailing, 6)
    }

    private func background(_ kind: DiffLine.Kind, _ selected: Bool) -> Color {
        switch kind {
        case .context: .clear
        case .addition: Theme.added.opacity(selected ? 0.27 : 0.15)
        case .deletion: Theme.removed.opacity(selected ? 0.27 : 0.15)
        }
    }
}

struct DiffText: View {
    let line: DiffLine
    var spans: [SyntaxSpan]?
    var wraps = false
    static func display(_ line: DiffLine) -> String { String(line.text.replacingOccurrences(of: "\t", with: "    ").prefix(2000)) }
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 0) {
            Text(line.kind == .addition ? "+" : line.kind == .deletion ? "−" : " ").frame(width: 16)
                .foregroundStyle(line.kind == .addition ? Theme.added : Theme.removed)
            text.fixedSize(horizontal: !wraps, vertical: true)
            if line.noNewline { Text("  no newline at end").foregroundStyle(Theme.secondary).italic() }
        }
        .font(Theme.mono).foregroundStyle(Theme.text)
    }

    private var text: Text {
        guard let spans, line.raw.count <= 2000 else { return Text(Self.display(line)) }
        var result = AttributedString()
        func add(_ range: Range<Int>, _ color: Color?) {
            guard !range.isEmpty else { return }
            let bytes = line.raw.dropFirst(range.lowerBound).prefix(range.count)
            var part = AttributedString(String(decoding: bytes, as: UTF8.self).replacingOccurrences(of: "\r", with: "").replacingOccurrences(of: "\t", with: "    "))
            part.foregroundColor = color
            result += part
        }
        var position = 0
        for span in spans {
            add(position..<max(position, span.range.lowerBound), nil)
            add(span.range, Theme.syntax(span.kind))
            position = span.range.upperBound
        }
        add(position..<max(position, line.raw.count), nil)
        return Text(result)
    }
}

/// Lines up removed and added lines for side-by-side display.
struct SplitRow: Identifiable {
    var left: DiffLine?
    var right: DiffLine?
    /// Line ids are unique across the file, so rows from different hunks never collide.
    var id: Int { (left ?? right)?.id ?? -1 }

    static func rows(_ lines: [DiffLine]) -> [SplitRow] {
        var rows: [SplitRow] = [], removed: [DiffLine] = [], added: [DiffLine] = []
        func flush() {
            for i in 0..<max(removed.count, added.count) {
                rows.append(SplitRow(left: i < removed.count ? removed[i] : nil, right: i < added.count ? added[i] : nil))
            }
            removed = []; added = []
        }
        for line in lines {
            switch line.kind {
            case .deletion:
                if !added.isEmpty { flush() }
                removed.append(line)
            case .addition: added.append(line)
            case .context:
                flush()
                rows.append(SplitRow(left: line, right: line))
            }
        }
        flush()
        return rows
    }
}

// MARK: - Conflicts, history, blame

struct ConflictView: View {
    @ObservedObject var model: RepoModel
    let path: String

    var body: some View {
        VStack(spacing: 0) {
            PaneHeader(model: model, icon: "exclamationmark.triangle.fill", title: path) {
                if let file = model.conflict {
                    let left = file.conflicts.filter { $0.choice == .unresolved }.count
                    Text(left == 0 ? "All conflicts resolved" : "\(left) of \(file.conflicts.count) left").foregroundStyle(Theme.secondary)
                }
                Button("Open in Editor") { NSWorkspace.shared.open(model.git.root.appendingPathComponent(path)) }
                Button("Save and Mark Resolved") { model.saveConflict(path) }
                    .prominentButton().disabled(model.conflict?.isResolved != true || model.conflict?.conflicts.isEmpty == true)
            }
            if let file = model.conflict {
                if file.conflicts.isEmpty {
                    Placeholder(icon: "doc.badge.gearshape", title: "No conflict markers in this file",
                                message: "One side may have deleted it, or you already edited it. Right-click it in the list to take a side or mark it resolved.")
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(Array(file.segments.enumerated()), id: \.offset) { _, segment in
                                switch segment {
                                case .text(let lines): block(Self.shorten(lines), color: .clear)
                                case .conflict(let conflict): view(conflict)
                                }
                            }
                        }
                    }
                }
            } else { ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity) }
        }
        .background(Theme.background)
    }

    /// Long unchanged stretches would push conflicts off screen.
    private static func shorten(_ lines: [String]) -> [String] {
        lines.count <= 16 ? lines : lines.prefix(6) + ["", "    ⋯ \(lines.count - 12) unchanged lines", ""] + lines.suffix(6)
    }

    private func block(_ lines: [String], color: Color, dimmed: Bool = false) -> some View {
        Text(lines.isEmpty ? "(nothing)" : lines.joined(separator: "\n").replacingOccurrences(of: "\r", with: ""))
            .font(Theme.mono).foregroundStyle(lines.isEmpty ? Theme.secondary : Theme.text).lineSpacing(3)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16).padding(.vertical, 6)
            .background(color).opacity(dimmed ? 0.35 : 1)
    }

    private func view(_ c: ConflictBlock) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text("Conflict \(c.id + 1)").fontWeight(.semibold)
                Spacer()
                choice("Use Current", .ours, c)
                choice("Use Incoming", .theirs, c)
                choice("Use Both", .both, c)
            }
            .controlSize(.small).padding(.horizontal, 12).frame(height: 34).background(Theme.panel)
            Text("Current: \(c.oursLabel)").font(.system(size: 11)).foregroundStyle(Theme.secondary).padding(.horizontal, 16).padding(.top, 6)
            block(c.ours, color: Color(nsColor: Theme.lanes[0]).opacity(0.16), dimmed: c.choice == .theirs)
            Text("Incoming: \(c.theirsLabel)").font(.system(size: 11)).foregroundStyle(Theme.secondary).padding(.horizontal, 16).padding(.top, 6)
            block(c.theirs, color: Color(nsColor: Theme.lanes[1]).opacity(0.16), dimmed: c.choice == .ours)
        }
        .overlay { RoundedRectangle(cornerRadius: 6).stroke(c.choice == .unresolved ? Theme.warning : Theme.border) }
        .clipShape(RoundedRectangle(cornerRadius: 6)).padding(.horizontal, 12).padding(.vertical, 6)
    }

    @ViewBuilder private func choice(_ title: String, _ value: ConflictBlock.Choice, _ c: ConflictBlock) -> some View {
        let label = Label(title, systemImage: c.choice == value ? "checkmark.circle.fill" : "circle")
        Button { model.conflict?.choose(value, for: c.id) } label: { label }
    }
}

struct HistoryView: View {
    @ObservedObject var model: RepoModel
    let path: String
    var body: some View {
        VStack(spacing: 0) {
            PaneHeader(model: model, icon: "clock.arrow.circlepath", title: path, subtitle: "\(model.fileHistory.count) commits changed this file") {
                Button("Blame") { model.center = .blame(path, at: nil) }
            }
            List(model.fileHistory, selection: Binding(
                get: { if case .commit(let sha) = model.selection { sha } else { nil } },
                set: { if let sha = $0 { model.selection = .commit(sha) } })) { commit in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(commit.subject).lineLimit(1)
                        Text("\(commit.author) · \(commit.date.full) · \(commit.shortSha)").font(.system(size: 11)).foregroundStyle(Theme.secondary)
                    }
                    .padding(.vertical, 3).tag(commit.sha)
                    .contextMenu { Button("Show in Graph") { model.reveal(commit.sha) } }
                }
                .scrollContentBackground(.hidden)
        }
        .background(Theme.background)
    }
}

struct BlameView: View {
    @ObservedObject var model: RepoModel
    let path: String
    var body: some View {
        VStack(spacing: 0) {
            PaneHeader(model: model, icon: "person.text.rectangle", title: path) {
                Button("History") { model.center = .history(path) }
            }
            if model.blame.isEmpty { ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity) }
            else {
                ScrollView([.vertical, .horizontal]) {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(model.blame) { line in
                            let first = line.number == 1 || model.blame[line.number - 2].sha != line.sha
                            HStack(spacing: 0) {
                                Button { if !line.isUncommitted { model.reveal(line.sha) } } label: {
                                    HStack(spacing: 6) {
                                        if first {
                                            Text(line.isUncommitted ? "Not committed" : line.author).lineLimit(1)
                                            Spacer(minLength: 0)
                                            Text(line.isUncommitted ? "" : line.date.relative).foregroundStyle(Theme.secondary)
                                        } else { Spacer() }
                                    }
                                    .font(.system(size: 11)).padding(.horizontal, 8).frame(width: 210, height: 18)
                                    .background(Theme.panel).contentShape(Rectangle())
                                }
                                .buttonStyle(.plain).help(line.summary)
                                Text("\(line.number)").font(.system(size: 11, design: .monospaced)).foregroundStyle(Theme.secondary)
                                    .frame(width: 46, alignment: .trailing).padding(.trailing, 10)
                                Text(line.text.replacingOccurrences(of: "\t", with: "    ")).font(Theme.mono).fixedSize()
                            }
                            .overlay(alignment: .top) { if first { Theme.border.frame(height: 1) } }
                        }
                    }
                    .frame(minWidth: 300 + CGFloat(model.blame.map(\.text.count).max() ?? 0) * Theme.monoAdvance, alignment: .leading)
                }
                .defaultScrollAnchor(.topLeading)  // macOS 26 centres short files otherwise
            }
        }
        .background(Theme.background)
    }
}
