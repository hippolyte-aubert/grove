#if DEBUG
import AppKit
import GroveCore

/// Development aid: `Grove --ui-check steps.txt outdir /repo…` plays mouse and keyboard
/// events through the real window and saves snapshots, without taking over the screen.
///
///     click X Y | dclick X Y | hold X Y | type TEXT | fill TEXT | key return|escape|LETTER | cmd LETTER | menu Title > Item | front TITLE | history PATH | blame PATH | action TITLE [> TITLE] | branch NAME > TITLE | redraw COUNT |
///     drag X Y X Y | press DIALOG BUTTON | pick MENU ITEM | file PATH > TITLE | gitlab SERVER TOKEN | bottom | size W H | selected | wait SECONDS | shot NAME | capture NAME | dark | light
///
/// Coordinates start at the top-left of the frontmost sheet, or of the main window.
@MainActor
enum UICheck {
    private static var serial = 0
    static var isRunning: Bool { CommandLine.arguments.contains("--ui-check") }

    /// Arguments after the step file and output folder.
    static var repositories: [String] {
        CommandLine.arguments.firstIndex(of: "--ui-check").map { Array(CommandLine.arguments.dropFirst($0 + 3)) } ?? []
    }

    static func runIfRequested() async {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--ui-check"), args.count > i + 2,
              let script = try? String(contentsOfFile: args[i + 1], encoding: .utf8) else { return }
        let output = URL(fileURLWithPath: args[i + 2])
        pretendActive()
        setvbuf(stdout, nil, _IONBF, 0)
        await pause(1.5)
        for line in script.split(separator: "\n") where !line.hasPrefix("#") {
            let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
            let argument = parts.count > 1 ? parts[1] : ""
            guard let window = target else { print("no window"); break }
            switch parts[0] {
            case "click", "dclick":
                let n = argument.split(separator: " ").compactMap { Double($0) }
                guard n.count == 2 else { continue }
                let point = NSPoint(x: n[0], y: window.frame.height - n[1])
                for count in 1...(parts[0] == "click" ? 1 : 2) {
                    // Posted rather than sent, because controls track the mouse in their own event loop.
                    for kind in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                        serial += 1
                        if let event = NSEvent.mouseEvent(with: kind, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                          windowNumber: window.windowNumber, context: nil, eventNumber: serial, clickCount: count, pressure: 1) {
                            NSApp.postEvent(event, atStart: false)
                        }
                        await pause(0.06)
                    }
                }
                await pause(0.5)
            case "hold":  // a slow click, with the window updating between press and release
                let n = argument.split(separator: " ").compactMap { Double($0) }
                guard n.count == 2 else { continue }
                for kind in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                    serial += 1
                    if let event = NSEvent.mouseEvent(with: kind, location: NSPoint(x: n[0], y: window.frame.height - n[1]), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                      windowNumber: window.windowNumber, context: nil, eventNumber: serial, clickCount: 1, pressure: 1) {
                        NSApp.postEvent(event, atStart: false)
                    }
                    await pause(0.15)
                    AppModel.shared.active?.objectWillChange.send()
                    await pause(0.15)
                }
                if let model = AppModel.shared.active, let table = table(in: window) {
                    var name = "\(model.selection.map { "\($0)" } ?? "none")"
                    if case .commit(let sha) = model.selection { name = model.commits.first { $0.sha == sha }?.subject ?? sha }
                    let i = table.selectedRow - model.workingCopies.count
                    print("held: row \(table.selectedRow) \(model.commits.indices.contains(i) ? model.commits[i].subject : "uncommitted changes"), selected \(name)")
                }
            case "type":
                window.makeKey()
                (window.firstResponder as? NSTextView)?.insertText(argument, replacementRange: NSRange(location: NSNotFound, length: 0))
                await pause(0.2)
            case "fill":  // like type, but replaces what's there
                window.makeKey()
                if let field = window.firstResponder as? NSTextView { field.insertText(argument, replacementRange: NSRange(location: 0, length: (field.string as NSString).length)) }
                await pause(0.2)
            case "key":
                let (text, code): (String, UInt16) = argument == "escape" ? ("\u{1b}", 53) : argument == "return" ? ("\r", 36) : (argument, 0)
                for type in [NSEvent.EventType.keyDown, .keyUp] {
                    if let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                    windowNumber: window.windowNumber, context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code) {
                        if type == .keyUp || !window.performKeyEquivalent(with: event) { window.sendEvent(event) }
                    }
                }
                await pause(0.6)
            case "menu":
                var menu = NSApp.mainMenu
                let path = argument.components(separatedBy: " > ")
                for (depth, title) in path.enumerated() {
                    if let menu { menu.delegate?.menuNeedsUpdate?(menu); menu.update() }  // what opening it does
                    guard let index = menu?.items.firstIndex(where: { $0.title == title }) else { print("no menu item \(title)"); break }
                    if depth == path.count - 1 { print(argument, menu?.items[index].isEnabled == true ? "enabled" : "DISABLED"); menu?.performActionForItem(at: index) } else { menu = menu?.items[index].submenu }
                }
                await pause(0.6)
            case "press":  // a button in a dialog
                func find(_ view: NSView) -> NSButton? { (view as? NSButton).flatMap { $0.title == argument ? $0 : nil } ?? view.subviews.lazy.compactMap(find).first }
                if let button = window.contentView.flatMap(find) { button.performClick(nil) } else { print("no button \(argument)") }
                await pause(1.5)
            case "gitlab":  // sign in: SERVER TOKEN
                let parts = argument.split(separator: " ").map(String.init)
                if parts.count == 2, let server = GitLabServer(parts[0]) { AppModel.shared.account.gitlab.signIn(to: server, token: parts[1]) }
                await pause(1)
            case "size":
                let n = argument.split(separator: " ").compactMap { Double($0) }
                if n.count == 2 { window.setContentSize(NSSize(width: n[0], height: n[1])) }
                await pause(0.6)
            case "selected":
                if case .commit(let sha)? = AppModel.shared.active?.selection { print("selected:", AppModel.shared.active?.commits.first { $0.sha == sha }?.subject ?? sha) }
                else { print("selected: not a commit") }
            case "wait": await pause(Double(argument) ?? 1)
            case "dark": NSApp.appearance = NSAppearance(named: .darkAqua); await pause(0.4)
            case "light": NSApp.appearance = NSAppearance(named: .aqua); await pause(0.4)
            case "cmd":
                // Command shortcuts go to the window first, then the menu bar, as in NSApplication.
                if let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: ProcessInfo.processInfo.systemUptime,
                                                windowNumber: window.windowNumber, context: nil, characters: argument, charactersIgnoringModifiers: argument, isARepeat: false, keyCode: 0) {
                    print("cmd \(argument)", window.performKeyEquivalent(with: event) || NSApp.mainMenu?.performKeyEquivalent(with: event) == true ? "handled" : "NOT HANDLED")
                }
                await pause(0.6)
            case "drag":
                let n = argument.split(separator: " ").compactMap { Double($0) }
                if n.count == 4 { await drag(in: window, from: NSPoint(x: n[0], y: window.frame.height - n[1]), to: NSPoint(x: n[2], y: window.frame.height - n[3])) }
                await pause(0.2)
            case "pick":
                let item = dropMenu?.items.flatMap { [$0] + ($0.submenu?.items ?? []) }.first { $0.title == argument }
                if let item, let action = item.action { NSApp.sendAction(action, to: item.target, from: item) } else { print("no drop item \(argument)") }
                await pause(1.2)
            case "file":  // from the menu of a changed file: PATH > TITLE
                if let model = AppModel.shared.active, let split = argument.range(of: " > "),
                   let file = (model.status.unstaged + model.status.staged).first(where: { $0.path == argument[..<split.lowerBound] }) {
                    let item = model.fileActions(for: file, source: model.status.unstaged.contains(file) ? .unstaged : .staged).first { $0.title == argument[split.upperBound...] }
                    if let run = item?.action { run() } else { print("no item \(argument)") }
                } else { print("no file \(argument)") }
                await pause(0.8)
            case "history": AppModel.shared.active?.center = .history(argument); await pause(0.8)
            case "action", "branch":  // from the menu of the selected commit or worktree, or of the branch named first
                var actions: [MenuAction] = [], argument = argument
                if parts[0] == "branch", let model = AppModel.shared.active, let split = argument.range(of: " > ") {
                    if let ref = model.refs.first(where: { $0.name == argument[..<split.lowerBound] }) { actions = model.actions(for: ref) }
                    argument = String(argument[split.upperBound...])
                } else if let model = AppModel.shared.active {
                    if case .worktree(let path) = model.selection, let tree = model.otherWorktrees.first(where: { $0.path == path }) { actions = model.actions(for: tree) }
                    if case .commit(let sha) = model.selection, let commit = model.commits.first(where: { $0.sha == sha }) { actions = model.actions(for: commit) }
                }
                var item: MenuAction?
                for title in argument.components(separatedBy: " > ") {
                    item = actions.first { $0.title == title }
                    actions = item?.children ?? []
                }
                if let item {
                    print("action \(argument)", item.enabled ? "enabled" : "DISABLED")
                    if item.enabled { item.action() }
                } else { print("no action \(argument)") }
                await pause(1)
            case "blame": AppModel.shared.active?.center = .blame(argument, at: nil); await pause(0.8)
            case "redraw":  // stress drawing: every visible view, many times, in both appearances
                for i in 0..<(Int(argument) ?? 100) {
                    if i % 25 == 0 { NSApp.appearance = NSAppearance(named: i % 50 == 0 ? .darkAqua : .aqua) }
                    func mark(_ view: NSView) { view.needsDisplay = true; view.subviews.forEach(mark) }
                    if let view = window.contentView { mark(view) }
                    await pause(0.004)
                }
            case "front":
                if let window = NSApp.windows.first(where: { $0.title == argument }) { window.orderFrontRegardless(); chosen = window }
                else { print("no window \(argument), only", NSApp.windows.map { "\($0.title) \($0.identifier?.rawValue ?? "") \($0.isVisible)" }) }
                await pause(0.4)
            case "bottom":  // scroll the front window's first list to its end
                func find(_ view: NSView) -> NSScrollView? { (view as? NSScrollView) ?? view.subviews.lazy.compactMap(find).first }
                if let scroll = window.contentView.flatMap(find), let page = scroll.documentView {
                    scroll.contentView.scroll(to: NSPoint(x: 0, y: page.isFlipped ? page.frame.height - scroll.contentView.bounds.height : 0))
                }
                await pause(0.4)
            case "shot":
                guard let view = window.contentView?.superview ?? window.contentView, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { continue }
                view.cacheDisplay(in: view.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?.write(to: output.appendingPathComponent(argument + ".png"))
            case "capture":
                // Out from under the real pointer, which highlights what it's over.
                let parent = window.sheetParent ?? window, origin = parent.frame.origin
                parent.setFrameOrigin(NSPoint(x: NSEvent.mouseLocation.x + 60, y: origin.y))
                await pause(0.5)
                defer { parent.setFrameOrigin(origin) }
                guard let image = screenImage(of: window) else { print("can't capture the window"); continue }
                try? NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?.write(to: output.appendingPathComponent(argument + ".png"))
            default: print("unknown step \(line)")
            }
        }
        exit(0)
    }

    /// The window as macOS draws it, glass included, which `shot` can't show. An app may capture its own windows
    /// without permission; recent SDKs hide the function that does it, hence the lookup.
    private static func screenImage(of window: NSWindow) -> CGImage? {
        typealias Capture = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage") else { return nil }
        // 8: just this window. 1 | 8: without its shadow, at full resolution.
        return unsafeBitCast(symbol, to: Capture.self)(.null, 8, UInt32(window.windowNumber), 1 | 8)?.takeRetainedValue()
    }

    /// Controls ignore the first click in an inactive window. Activating would pull the user
    /// away from what they're doing, so report this process as active to itself instead.
    private static func pretendActive() {
        let yes: @convention(block) (AnyObject) -> Bool = { _ in true }
        for (owner, name): (AnyClass, String) in [(NSWindow.self, "isKeyWindow"), (NSWindow.self, "isMainWindow"), (NSApplication.self, "isActive")] {
            if let method = class_getInstanceMethod(owner, Selector((name))) { method_setImplementation(method, imp_implementationWithBlock(yes)) }
        }
    }

    private static var dropMenu: NSMenu?

    private static func table(in window: NSWindow) -> GraphNSTableView? {
        func find(_ view: NSView) -> GraphNSTableView? { view as? GraphNSTableView ?? view.subviews.lazy.compactMap(find).first }
        return window.contentView.flatMap(find)
    }

    /// Presses and moves the mouse to start a real drag session, then hands the drop to the table's
    /// own drop handling. The window server only delivers drops for a physical mouse button.
    private static func drag(in window: NSWindow, from: NSPoint, to: NSPoint) async {
        guard let table = table(in: window), let delegate = table.delegate as? GraphTable.Coordinator else { return }
        dropMenu = nil
        table.draggedRefs = []
        func event(_ kind: NSEvent.EventType, _ point: NSPoint) -> NSEvent? {
            serial += 1
            return NSEvent.mouseEvent(with: kind, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                      windowNumber: window.windowNumber, context: nil, eventNumber: serial, clickCount: 1, pressure: 1)
        }
        // Queue the movement, then deliver the press: tracking loops read the rest from the queue.
        let press = event(.leftMouseDown, from)
        for step in 1...6 {
            let part = Double(step) / 6
            if let move = event(.leftMouseDragged, NSPoint(x: from.x + (to.x - from.x) * part, y: from.y + (to.y - from.y) * part)) { NSApp.postEvent(move, atStart: false) }
        }
        if let release = event(.leftMouseUp, to) { NSApp.postEvent(release, atStart: false) }
        if let press { window.sendEvent(press) }
        for _ in 0..<40 where table.dragSource.isDragging { await pause(0.1) }
        await pause(0.2)
        let dragged = table.draggedRefs.map(\.name)
        print("drag session:", dragged.isEmpty ? "none" : dragged.joined(separator: " + "))
        guard !dragged.isEmpty else { return }

        let info = FakeDrop(location: to, source: table.dragSource, window: window)
        let row = table.row(at: table.convert(to, from: nil))
        let operation = delegate.tableView(table, validateDrop: info, proposedRow: row + 1, proposedDropOperation: .above)
        guard operation == .move else { print("  (drop refused)"); return }
        // The menu runs its own event loop, so read and close it from a notification.
        let token = NotificationCenter.default.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: nil) { note in
            let menu = note.object as? NSMenu
            MainActor.assumeIsolated { dropMenu = menu }
            // Close it once it is fully open; cancelling while it opens leaves it tracking forever.
            RunLoop.main.perform(inModes: [.eventTracking, .default]) { MainActor.assumeIsolated { dropMenu?.cancelTracking() } }
        }
        print("  accepted:", delegate.tableView(table, acceptDrop: info, row: row, dropOperation: .on))
        table.dragSource.finish()
        await pause(0.4)
        NotificationCenter.default.removeObserver(token)
        for item in dropMenu?.items ?? [] {
            print("  ·", item.isSeparatorItem ? "—" : item.title)
            for sub in item.submenu?.items ?? [] { print("      ·", sub.isSeparatorItem ? "—" : sub.title) }
        }
    }

    @MainActor private final class FakeDrop: NSObject, NSDraggingInfo {
        let draggingLocation: NSPoint
        let draggingSource: Any?
        let draggingDestinationWindow: NSWindow?
        init(location: NSPoint, source: Any, window: NSWindow) {
            draggingLocation = location
            draggingSource = source
            draggingDestinationWindow = window
        }
        let draggingSourceOperationMask: NSDragOperation = .move
        let draggedImageLocation = NSPoint.zero
        let draggedImage: NSImage? = nil
        let draggingPasteboard = NSPasteboard(name: .drag)
        let draggingSequenceNumber = 0
        var draggingFormation = NSDraggingFormation.default
        var animatesToDestination = false
        var numberOfValidItemsForDrop = 1
        let springLoadingHighlight = NSSpringLoadingHighlight.none
        func slideDraggedImage(to screenPoint: NSPoint) {}
        func enumerateDraggingItems(options: NSDraggingItemEnumerationOptions, for view: NSView?, classes: [AnyClass],
                                    searchOptions: [NSPasteboard.ReadingOptionKey: Any], using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
        func resetSpringLoading() {}
    }

    /// Stands in for the browser: follows the sign-in page's redirect without opening anything.
    /// With `GROVE_REAL_BROWSER` set, the real one is used.
    static func browse(_ page: URL) async throws -> URL? {
        guard isRunning, ProcessInfo.processInfo.environment["GROVE_REAL_BROWSER"] == nil else { return nil }
        final class Stop: NSObject, URLSessionTaskDelegate {
            func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest) async -> URLRequest? { nil }
        }
        let (_, response) = try await URLSession.shared.data(from: page, delegate: Stop())
        return (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Location").flatMap(URL.init(string:))
    }

    /// Set by `front` until that window closes, because an app in the background can't rely on window order.
    private static weak var chosen: NSWindow?
    private static var target: NSWindow? {
        var window = chosen.flatMap { $0.isVisible ? $0 : nil } ?? NSApp.orderedWindows.first { $0.isVisible && $0.frame.width > 300 && $0.sheetParent == nil }
        while let sheet = window?.attachedSheet { window = sheet }
        return window
    }
    private static func pause(_ seconds: Double) async { try? await Task.sleep(for: .seconds(seconds)) }
}
#endif
