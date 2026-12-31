import AppKit
import GroveCore
import SwiftUI

/// The commit graph. An AppKit table draws only visible rows, so very long
/// histories scroll smoothly.
struct GraphTable: NSViewRepresentable {
    @ObservedObject var model: RepoModel
    /// Room for the toolbar. Rows scroll through it.
    var topInset: CGFloat = 0

    static let rowHeight: CGFloat = 30
    static let laneWidth: CGFloat = 20
    static let inset: CGFloat = 18
    static func x(_ column: Int) -> CGFloat { inset + CGFloat(column) * laneWidth }

    func makeCoordinator() -> Coordinator { Coordinator(model) }

    func makeNSView(context: Context) -> NSScrollView {
        let table = GraphNSTableView()
        table.style = .plain
        table.rowHeight = Self.rowHeight
        table.intercellSpacing = .zero
        table.backgroundColor = Theme.nsBackground
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.allowsColumnReordering = false
        table.allowsEmptySelection = true
        table.gridStyleMask = []
        table.setAccessibilityLabel("Commit graph")
        for (id, title, width, minimum) in [("refs", "Branch / Tag", 170.0, 60.0), ("graph", "Graph", 110, 40), ("message", "Commit Message", 320, 120),
                                            ("author", "Author", 120, 50), ("date", "Date", 100, 50), ("sha", "SHA", 68, 50)] {
            let column = NSTableColumn(identifier: .init(id))
            column.title = "  " + title  // lines up with the cell text
            column.width = width
            column.minWidth = minimum
            column.resizingMask = id == "message" ? [.autoresizingMask, .userResizingMask] : .userResizingMask
            table.addTableColumn(column)
        }
        let coordinator = context.coordinator
        table.dataSource = coordinator
        table.delegate = coordinator
        table.target = coordinator
        table.doubleAction = #selector(Coordinator.doubleClicked)
        table.menuProvider = { [weak coordinator] row in coordinator?.menu(for: row) }
        table.registerForDraggedTypes([.groveBranch])
        coordinator.table = table

        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.automaticallyAdjustsContentInsets = false
        scroll.contentInsets.top = topInset
        scroll.contentView.postsBoundsChangedNotifications = true
        let center = NotificationCenter.default
        center.addObserver(coordinator, selector: #selector(Coordinator.scrolled), name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        center.addObserver(coordinator, selector: #selector(Coordinator.redraw), name: AvatarStore.didChange, object: nil)
        return scroll
    }

    func updateNSView(_ view: NSScrollView, context: Context) {
        if view.contentInsets.top != topInset {
            let isAtTop = view.contentView.bounds.minY <= -view.contentInsets.top
            view.contentInsets.top = topInset
            if isAtTop { view.contentView.scroll(to: NSPoint(x: view.contentView.bounds.minX, y: -topInset)); view.reflectScrolledClipView(view.contentView) }
        }
        context.coordinator.update()
    }

    static func dismantleNSView(_ view: NSScrollView, coordinator: Coordinator) {
        NotificationCenter.default.removeObserver(coordinator)
    }

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        let model: RepoModel
        weak var table: NSTableView?
        private var version = -1
        private var fittedColumns = -1
        private var updatingSelection = false
        private var matches: Set<String>?

        init(_ model: RepoModel) { self.model = model }

        private var offset: Int { model.workingCopies.count }
        private func commit(_ row: Int) -> Commit? {
            let i = row - offset
            return model.commits.indices.contains(i) ? model.commits[i] : nil
        }

        func update() {
            guard let table else { return }
            if version != model.graphVersion {
                version = model.graphVersion
                matches = model.matches.map(Set.init)
                fitGraphColumn()
                table.reloadData()
            }
            var target: Int?
            switch model.selection {
            case .workingCopy: target = model.workingCopies.firstIndex { $0.worktree == nil }
            case .worktree(let path): target = model.workingCopies.firstIndex { $0.worktree?.path == path }
            case .commit(let sha): target = model.commits.firstIndex { $0.sha == sha }.map { $0 + offset }
            default: break
            }
            if table.selectedRow != (target ?? -1) {
                updatingSelection = true
                if let target { table.selectRowIndexes([target], byExtendingSelection: false) } else { table.deselectAll(nil) }
                updatingSelection = false
            }
            if model.revealed != nil {
                if let target { table.scrollRowToVisible(target) }
                Task { model.revealed = nil }
            }
        }

        /// Fits the column to the graph, but leaves it alone once the user has resized it.
        private func fitGraphColumn() {
            guard let column = table?.tableColumn(withIdentifier: .init("graph")) else { return }
            let widest = min(model.rows.prefix(400).map(\.maxColumn).max() ?? 0, 13)
            guard widest != fittedColumns else { return }
            fittedColumns = widest
            column.width = max(GraphTable.x(widest) + GraphTable.inset, 64)
            table?.sizeToFit()
        }

        @objc func redraw() { table?.enumerateAvailableRowViews { view, _ in view.subviews.forEach { $0.needsDisplay = true } } }

        @objc func scrolled() {
            guard let table, table.rows(in: table.visibleRect).upperBound >= table.numberOfRows - 20, table.numberOfRows > 50 else { return }
            model.loadMore()
        }

        @objc func doubleClicked() {
            guard let table else { return }
            if model.workingCopies.indices.contains(table.clickedRow), let tree = model.workingCopies[table.clickedRow].worktree { return model.open(tree) }
            guard let commit = commit(table.clickedRow) else { return }
            let refs = model.refsBySha[commit.sha] ?? []
            if let ref = refs.first(where: { $0.kind == .local && !$0.isHead }) ?? refs.first(where: { $0.kind == .remote }), !refs.contains(where: \.isHead) {
                model.checkout(ref)
            }
        }

        func menu(for row: Int) -> NSMenu? {
            if let commit = commit(row) { return ActionMenuItem.menu(model.actions(for: commit)) }
            guard model.workingCopies.indices.contains(row) else { return nil }
            if let tree = model.workingCopies[row].worktree { return ActionMenuItem.menu(model.actions(for: tree)) }
            return ActionMenuItem.menu([
                MenuAction(title: "Stage All Changes") { [model] in model.stageAll() },
                MenuAction(title: "Stash Changes…") { [model] in model.sheet = .stash() },
            ])
        }

        // MARK: Dragging branches

        private var dragged: [Ref] { (table as? GraphNSTableView)?.draggedRefs ?? [] }

        func dropMenu(at row: Int) -> [MenuAction] {
            guard let commit = commit(row) else { return [] }
            let targets = GraphCell.pills(model.refsBySha[commit.sha] ?? [], detachedHead: false).compactMap(\.ref).filter { $0.kind != .tag }
            // The repository may have refreshed mid-drag: use each branch as it is now.
            let sources = dragged.compactMap { old in model.refs.first { $0.id == old.id } }
            return model.dropActions(sources, on: targets)
        }

        func tableView(_ tableView: NSTableView, validateDrop info: NSDraggingInfo, proposedRow: Int, proposedDropOperation: NSTableView.DropOperation) -> NSDragOperation {
            // Rows are the targets; ignore the gaps between them that a table proposes by default.
            let row = tableView.row(at: tableView.convert(info.draggingLocation, from: nil))
            guard info.draggingSource as AnyObject === (tableView as? GraphNSTableView)?.dragSource, model.busy == nil, row >= 0, !dropMenu(at: row).isEmpty else { return [] }
            tableView.setDropRow(row, dropOperation: .on)
            return .move
        }

        func tableView(_ tableView: NSTableView, acceptDrop info: NSDraggingInfo, row: Int, dropOperation: NSTableView.DropOperation) -> Bool {
            let actions = dropMenu(at: row)
            guard !actions.isEmpty, let source = (tableView as? GraphNSTableView)?.dragSource else { return false }
            let point = tableView.convert(info.draggingLocation, from: nil)
            source.afterDrop = { ActionMenuItem.menu(actions).popUp(positioning: nil, at: point, in: tableView) }
            return true
        }

        func numberOfRows(in tableView: NSTableView) -> Int { model.rows.count }

        /// A row is highlighted when the mouse goes down, but the change is only final when it comes up.
        /// Store it right away: `update()` puts the stored selection back, and would undo a click still in progress.
        func tableViewSelectionIsChanging(_ notification: Notification) { storeSelection() }
        func tableViewSelectionDidChange(_ notification: Notification) { storeSelection() }

        private func storeSelection() {
            guard !updatingSelection, let table, table.selectedRow >= 0 else { return }
            if let commit = commit(table.selectedRow) { model.selection = .commit(commit.sha) }
            else if model.workingCopies.indices.contains(table.selectedRow) {
                model.selection = model.workingCopies[table.selectedRow].worktree.map { .worktree($0.path) } ?? .workingCopy
            }
        }

        /// Clicking the empty area below the last commit keeps the current selection.
        func tableView(_ tableView: NSTableView, selectionIndexesForProposedSelection proposed: IndexSet) -> IndexSet {
            proposed.isEmpty ? tableView.selectedRowIndexes : proposed
        }

        func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { GraphRowView() }

        func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
            guard let column, model.rows.indices.contains(row) else { return nil }
            let cell = tableView.makeView(withIdentifier: column.identifier, owner: nil) as? GraphCell ?? GraphCell()
            cell.identifier = column.identifier
            let commit = commit(row)
            let refs = commit.flatMap { model.refsBySha[$0.sha] } ?? []
            let worktree = model.workingCopies.indices.contains(row) ? model.workingCopies[row].worktree : nil
            cell.content = GraphCell.Content(
                column: column.identifier.rawValue, commit: commit, row: model.rows[row],
                pills: column.identifier.rawValue == "message" ? [] : GraphCell.pills(refs, detachedHead: model.status.branch == nil && commit != nil && commit?.sha == model.status.headSha,
                                                                                                    worktrees: commit == nil ? [] : model.otherWorktrees, on: commit?.sha),
                worktree: worktree?.name,
                changedFiles: (worktree.map { model.worktreeStatus[$0.path] ?? WorkingStatus() } ?? model.status).changedFileCount,
                dimmed: matches.map { set in commit.map { !set.contains($0.sha) } ?? true } ?? false)
            return cell
        }
    }
}

extension NSPasteboard.PasteboardType {
    static let groveBranch = NSPasteboard.PasteboardType("app.grove.branch")
}

/// Branches can be moved within Grove, but not dropped into other apps.
final class BranchDragSource: NSObject, NSDraggingSource {
    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .withinApplication ? .move : []
    }

    private(set) var isDragging = false
    /// Runs once the drag has completely finished. A menu opened any earlier would run
    /// inside the drag's own event loop.
    var afterDrop: (() -> Void)?

    func draggingSession(_ session: NSDraggingSession, willBeginAt screenPoint: NSPoint) { isDragging = true }
    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) { finish() }

    func finish() {
        isDragging = false
        guard let next = afterDrop else { return }
        afterDrop = nil
        RunLoop.main.perform { next() }
    }
}

final class GraphNSTableView: NSTableView {
    var menuProvider: ((Int) -> NSMenu?)?
    /// Branches being dragged, set when a drag starts.
    var draggedRefs: [Ref] = []
    let dragSource = BranchDragSource()

    /// Branch labels start their own drags. A table reads vertical movement as list selection,
    /// and dragging up or down is exactly how you get from one branch to another.
    override func mouseDown(with event: NSEvent) {
        draggedRefs = []
        let start = convert(event.locationInWindow, from: nil)
        let row = row(at: start), column = column(at: start)
        guard event.clickCount == 1, row >= 0, column >= 0, let window,
              let cell = view(atColumn: column, row: row, makeIfNecessary: false) as? GraphCell else { return super.mouseDown(with: event) }
        let branches = cell.branches(at: cell.convert(start, from: self))
        guard !branches.isEmpty else { return super.mouseDown(with: event) }

        while let next = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            if next.type == .leftMouseUp {
                // Just a click: replay it so selecting and double-clicking work as usual.
                NSApp.postEvent(next, atStart: true)
                return super.mouseDown(with: event)
            }
            let point = convert(next.locationInWindow, from: nil)
            guard hypot(point.x - start.x, point.y - start.y) > 4 else { continue }
            draggedRefs = branches
            let item = NSPasteboardItem()
            item.setString(branches.map(\.name).joined(separator: "\n"), forType: .groveBranch)
            let image = cell.dragImage(branches.count == 1 ? branches[0].name : "\(branches.count) branches")
            let dragging = NSDraggingItem(pasteboardWriter: item)
            dragging.setDraggingFrame(NSRect(x: point.x + 10, y: point.y - image.size.height / 2, width: image.size.width, height: image.size.height), contents: image)
            beginDraggingSession(with: [dragging], event: event, source: dragSource)
            return
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let row = row(at: convert(event.locationInWindow, from: nil))
        guard row >= 0 else { return nil }
        selectRowIndexes([row], byExtendingSelection: false)
        return menuProvider?(row)
    }
}

final class GraphRowView: NSTableRowView {
    override func drawSelection(in dirtyRect: NSRect) {
        Theme.nsAccent.withAlphaComponent(isEmphasized ? 0.24 : 0.15).setFill()
        bounds.fill()
    }
    override func drawDraggingDestinationFeedback(in dirtyRect: NSRect) {
        Theme.nsAccent.withAlphaComponent(0.2).setFill()
        bounds.fill()
        let outline = NSBezierPath(roundedRect: bounds.insetBy(dx: 2, dy: 2), xRadius: 5, yRadius: 5)
        outline.lineWidth = 2
        Theme.nsAccent.setStroke()
        outline.stroke()
    }
    // Keep our own text colours when selected.
    override var interiorBackgroundStyle: NSView.BackgroundStyle { .normal }
}

/// Fonts and styles for the graph cells, created once and kept for the app's lifetime.
/// Creating the monospaced font on every draw crashed CoreText intermittently
/// (a nil attribute while it copied the font), and sharing them is cheaper too.
private enum CellStyle {
    static let body = NSFont.systemFont(ofSize: 12)
    static let bodyBold = NSFont.systemFont(ofSize: 12, weight: .semibold)
    static let sha = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
    static let pill = NSFont.systemFont(ofSize: 11, weight: .medium)
    static let pillHead = NSFont.systemFont(ofSize: 11, weight: .bold)
    static let badge = NSFont.systemFont(ofSize: 10, weight: .semibold)
    static let initials = NSFont.systemFont(ofSize: 8.5, weight: .bold)
    static let truncateTail = style(.byTruncatingTail)
    static let truncateMiddle = style(.byTruncatingMiddle)

    private static func style(_ mode: NSLineBreakMode) -> NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = mode
        return style.copy() as? NSParagraphStyle ?? style
    }
}

final class GraphCell: NSView {
    struct Pill {
        var title: String
        var symbols: [String]
        var isHead = false
        var ref: Ref?
    }
    struct Content {
        var column: String
        var commit: Commit?
        var row: GraphRow
        var pills: [Pill]
        /// The folder an uncommitted-changes row belongs to, when it isn't the open one.
        var worktree: String?
        var changedFiles: Int
        var dimmed: Bool
    }

    var content: Content? {
        didSet {
            needsDisplay = true
            guard let content else { return }
            toolTip = switch content.column {
            case "refs": content.pills.isEmpty ? nil : content.pills.map(\.title).joined(separator: "\n")
                + (content.pills.contains { $0.ref != nil && $0.ref?.kind != .tag } ? "\n\nDrag onto another branch to merge or rebase" : "")
            case "message": content.commit?.subject ?? uncommitted(content)
            case "author": content.commit.map { "\($0.author) <\($0.email)>" }
            case "date": content.commit?.date.full
            default: nil
            }
            setAccessibilityElement(true)
            setAccessibilityRole(.staticText)
            setAccessibilityLabel(accessibilityText(content))
        }
    }
    override var isFlipped: Bool { true }
    override var clipsToBounds: Bool { get { true } set {} }

    /// Merges `main` and `origin/main` into one label when they sit on the same commit.
    /// Branches checked out in another worktree get a folder, and so do worktrees without a branch.
    static func pills(_ refs: [Ref], detachedHead: Bool, worktrees: [Worktree] = [], on sha: String? = nil) -> [Pill] {
        var pills: [Pill] = detachedHead ? [Pill(title: "HEAD", symbols: ["scope"], isHead: true)] : []
        let locals = refs.filter { $0.kind == .local }.sorted { $0.isHead && !$1.isHead }
        var remotes = refs.filter { $0.kind == .remote }
        for local in locals {
            var symbols = ["laptopcomputer"]
            if let match = remotes.firstIndex(where: { $0.name == local.upstreamName }) {
                symbols.append("cloud")
                remotes.remove(at: match)
            }
            if worktrees.contains(where: { $0.branch == local.name }) { symbols.append("folder") }
            pills.append(Pill(title: local.name, symbols: symbols, isHead: local.isHead, ref: local))
        }
        pills += worktrees.filter { $0.branch == nil && $0.head == sha }.map { Pill(title: $0.name, symbols: ["folder"]) }
        pills += remotes.map { Pill(title: $0.name, symbols: ["cloud"], ref: $0) }
        pills += refs.filter { $0.kind == .tag }.map { Pill(title: $0.name, symbols: ["tag"], ref: $0) }
        return pills
    }

    private func uncommitted(_ c: Content) -> String {
        (c.changedFiles == 1 ? "1 uncommitted change" : "\(c.changedFiles) uncommitted changes") + (c.worktree.map { " in \($0)" } ?? "")
    }

    private func accessibilityText(_ c: Content) -> String {
        guard let commit = c.commit else { return c.column == "message" ? uncommitted(c) : "" }
        return switch c.column {
        case "refs": c.pills.map(\.title).joined(separator: ", ")
        case "message": commit.subject
        case "author": commit.author
        case "date": commit.date.full
        case "sha": commit.shortSha
        default: ""
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let content else { return }
        let alpha: CGFloat = content.dimmed ? 0.28 : 1
        NSGraphicsContext.current?.cgContext.setAlpha(alpha)
        switch content.column {
        case "refs": drawPills(content)
        case "graph": drawGraph(content)
        case "message": drawMessage(content)
        case "author": text(content.commit?.author ?? "", color: Theme.nsSecondary)
        case "date": text(content.commit?.date.relative ?? "", color: Theme.nsSecondary)
        case "sha": text(content.commit?.shortSha ?? "", color: Theme.nsSecondary, font: CellStyle.sha)
        default: break
        }
    }

    private func text(_ string: String, color: NSColor, font: NSFont = CellStyle.body, x: CGFloat = 8) {
        let attributed = NSAttributedString(string: string, attributes: [.font: font, .foregroundColor: color, .paragraphStyle: CellStyle.truncateTail])
        let height = attributed.size().height
        attributed.draw(with: NSRect(x: x, y: (bounds.height - height) / 2, width: max(bounds.width - x - 6, 0), height: height),
                        options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
    }

    private func drawMessage(_ c: Content) {
        guard let commit = c.commit else {
            text(uncommitted(c), color: Theme.nsText, font: CellStyle.bodyBold)
            return
        }
        // Merges and stashes are secondary, so real work stands out while scanning.
        text(commit.subject, color: commit.isMerge || commit.stash != nil ? Theme.nsSecondary : Theme.nsText)
    }

    /// Where the label and its "+2" badge were last drawn, for starting drags.
    private var pillRect = NSRect.zero, badgeRect = NSRect.zero

    /// Lets a branch be dragged straight from an inactive window, as Finder does with files.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        guard let event else { return false }
        return !branches(at: convert(event.locationInWindow, from: nil)).isEmpty
    }

    /// The label drags its own branch; the badge drags the other branches on this commit.
    func branches(at point: NSPoint) -> [Ref] {
        guard let content, content.column == "refs" else { return [] }
        let pills = pillRect.contains(point) ? content.pills.prefix(1) : badgeRect.contains(point) ? content.pills.dropFirst() : []
        return pills.compactMap(\.ref).filter { $0.kind != .tag }
    }

    func dragImage(_ title: String) -> NSImage {
        let color = Theme.lane(content?.row.column ?? 0), appearance = effectiveAppearance
        let text = NSAttributedString(string: title, attributes: [.font: CellStyle.pillHead, .foregroundColor: Theme.nsBackground])
        let size = NSSize(width: ceil(text.size().width) + 16, height: 22)
        return NSImage(size: size, flipped: false) { rect in
            appearance.performAsCurrentDrawingAppearance {
                color.setFill()
                NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6).fill()
                text.draw(at: NSPoint(x: 8, y: (rect.height - text.size().height) / 2))
            }
            return true
        }
    }

    private func drawPills(_ c: Content) {
        pillRect = .zero
        badgeRect = .zero
        guard !c.pills.isEmpty else { return }
        let color = Theme.lane(c.row.column)
        let mid = bounds.midY
        var x: CGFloat = 8
        let more = c.pills.count - 1
        let badge = more > 0 ? NSAttributedString(string: "+\(more)", attributes: [.font: CellStyle.badge, .foregroundColor: Theme.nsSecondary]) : nil
        let pill = c.pills[0]
        let title = NSMutableAttributedString(string: pill.title, attributes: [
            .font: pill.isHead ? CellStyle.pillHead : CellStyle.pill,
            .foregroundColor: pill.isHead ? Theme.nsBackground : Theme.nsText,
        ])
        let icons = pill.symbols.compactMap { Self.symbol($0, color: pill.isHead ? Theme.nsBackground : Theme.nsText) }
        let iconWidth = icons.reduce(0) { $0 + $1.size.width + 4 }
        let reserved = (badge?.size().width ?? 0) + (badge == nil ? 14 : 22)
        let titleWidth = min(ceil(title.size().width), max(bounds.width - x - iconWidth - 14 - reserved, 12))
        let rect = NSRect(x: x, y: mid - 9.5, width: titleWidth + iconWidth + 14, height: 19)
        pillRect = rect

        color.withAlphaComponent(0.55).setFill()
        NSRect(x: rect.maxX, y: mid - 0.75, width: max(bounds.width - rect.maxX, 0), height: 1.5).fill()
        let shape = NSBezierPath(roundedRect: rect, xRadius: 5, yRadius: 5)
        if pill.isHead { color.setFill(); shape.fill() }
        else {
            Theme.nsBackground.setFill(); shape.fill()
            color.withAlphaComponent(0.26).setFill(); shape.fill()
        }
        x += 7
        title.addAttribute(.paragraphStyle, value: CellStyle.truncateMiddle, range: NSRange(location: 0, length: title.length))
        title.draw(with: NSRect(x: x, y: mid - title.size().height / 2, width: titleWidth, height: title.size().height),
                   options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
        x += titleWidth + 4
        for icon in icons {
            icon.draw(in: NSRect(x: x, y: mid - icon.size.height / 2, width: icon.size.width, height: icon.size.height),
                      from: .zero, operation: .sourceOver, fraction: 0.8, respectFlipped: true, hints: nil)
            x += icon.size.width + 4
        }
        if let badge {
            let box = NSRect(x: rect.maxX + 4, y: mid - 7, width: badge.size().width + 6, height: 14)
            badgeRect = box
            Theme.nsBackground.setFill()
            NSBezierPath(roundedRect: box, xRadius: 4, yRadius: 4).fill()
            badge.draw(at: NSPoint(x: box.minX + 3, y: mid - badge.size().height / 2))
        }
    }

    private static func symbol(_ name: String, color: NSColor) -> NSImage? {
        NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 9, weight: .semibold).applying(.init(paletteColors: [color])))
    }

    private func drawGraph(_ c: Content) {
        let row = c.row, height = bounds.height, mid = bounds.midY
        let nodeX = GraphTable.x(row.column)
        let color = Theme.lane(row.column)
        let radius: CGFloat = 8

        func stroke(_ lane: GraphLane, _ build: (NSBezierPath) -> Void) {
            let path = NSBezierPath()
            path.lineWidth = 2
            if lane.dashed { path.setLineDash([3, 3], count: 2, phase: 0) }
            build(path)
            Theme.lane(lane.column).setStroke()
            path.stroke()
        }

        if !c.pills.isEmpty {
            color.withAlphaComponent(0.55).setFill()
            NSRect(x: 0, y: mid - 0.75, width: nodeX, height: 1.5).fill()
        }
        for lane in row.through {
            let x = GraphTable.x(lane.column)
            stroke(lane) { $0.move(to: NSPoint(x: x, y: 0)); $0.line(to: NSPoint(x: x, y: height)) }
        }
        // `edge` is the row border the lane crosses: the top when arriving, the bottom when leaving.
        for (lanes, edge) in [(row.into, CGFloat(0)), (row.out, height)] {
            for lane in lanes {
                let x = GraphTable.x(lane.column)
                stroke(lane) { path in
                    path.move(to: NSPoint(x: x, y: edge))
                    guard lane.column != row.column else { path.line(to: NSPoint(x: x, y: mid)); return }
                    let vertical: CGFloat = edge == 0 ? -1 : 1, side: CGFloat = nodeX > x ? 1 : -1
                    path.line(to: NSPoint(x: x, y: mid + vertical * radius))
                    path.curve(to: NSPoint(x: x + side * radius, y: mid),
                               controlPoint1: NSPoint(x: x, y: mid + vertical * radius * 0.45),
                               controlPoint2: NSPoint(x: x + side * radius * 0.55, y: mid))
                    path.line(to: NSPoint(x: nodeX, y: mid))
                }
            }
        }
        drawNode(c, at: NSPoint(x: nodeX, y: mid), color: color)
    }

    private func drawNode(_ c: Content, at p: NSPoint, color: NSColor) {
        func circle(_ r: CGFloat) -> NSBezierPath { NSBezierPath(ovalIn: NSRect(x: p.x - r, y: p.y - r, width: r * 2, height: r * 2)) }
        guard let commit = c.commit else {
            let ring = circle(8)
            Theme.nsBackground.setFill(); ring.fill()
            ring.lineWidth = 1.5
            ring.setLineDash([3, 2.5], count: 2, phase: 0)
            color.setStroke(); ring.stroke()
            return
        }
        if commit.stash != nil {
            let box = NSBezierPath(roundedRect: NSRect(x: p.x - 8, y: p.y - 8, width: 16, height: 16), xRadius: 4, yRadius: 4)
            Theme.nsBackground.setFill(); box.fill()
            box.lineWidth = 1.5
            color.setStroke(); box.stroke()
            if let icon = Self.symbol("tray.full", color: color) {
                icon.draw(in: NSRect(x: p.x - icon.size.width / 2, y: p.y - icon.size.height / 2, width: icon.size.width, height: icon.size.height),
                          from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            }
            return
        }
        if commit.isMerge {
            Theme.nsBackground.setFill(); circle(6.5).fill()
            color.setFill(); circle(4.5).fill()
            return
        }
        Theme.nsBackground.setFill(); circle(11.5).fill()
        color.setFill(); circle(10.5).fill()
        if let image = AvatarStore.shared.image(for: commit.email) {
            NSGraphicsContext.saveGraphicsState()
            circle(9).addClip()
            image.draw(in: NSRect(x: p.x - 9, y: p.y - 9, width: 18, height: 18), from: .zero, operation: .sourceOver,
                       fraction: 1, respectFlipped: true, hints: nil)
            NSGraphicsContext.restoreGraphicsState()
        } else {
            let label = NSAttributedString(string: AvatarStore.initials(commit.author), attributes: [
                .font: CellStyle.initials, .foregroundColor: Theme.nsBackground])
            let size = label.size()
            label.draw(at: NSPoint(x: p.x - size.width / 2, y: p.y - size.height / 2))
        }
    }
}
