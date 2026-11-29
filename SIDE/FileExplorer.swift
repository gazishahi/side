import AppKit
import SideAgents
import UniformTypeIdentifiers

/// Make's file explorer: a transient glass overlay over the leading edge, never a permanent
/// sidebar (Direction 02 rules those out). Its own component so Make only hosts it.
///
/// A view in the window, not a window of its own: as a child window it floated over everything
/// the window drew, the palette and Find included, and as the key window it took the keyboard,
/// so ⌃⇥ and the window's own keys stopped (the owner, 2026-11-05).
///
/// Built to stay fast on any project: folders load their contents the first time they are
/// expanded (the old tree was built from the whole 25 000-file index before it could show a
/// row), rows are reused, icons are cached per file type, and file-system changes reload only
/// the folders they touched — keeping what's expanded and what's selected.
@MainActor
final class FileExplorer: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate, NSMenuDelegate, NSTextFieldDelegate {
    /// One file or folder. `children` is nil until the folder is first expanded.
    final class Node {
        let url: URL
        var name: String { url.lastPathComponent }
        let isDirectory: Bool
        weak var parent: Node?
        var children: [Node]?
        init(url: URL, isDirectory: Bool, parent: Node?) {
            self.url = url.standardizedFileURL
            self.isDirectory = isDirectory
            self.parent = parent
        }
    }

    enum GitMark { case modified, added, conflicted }

    /// Which edge the explorer slides in from. A preference — Settings › General, or the
    /// button in the explorer's own header.
    enum Side: String, CaseIterable {
        case left, right
        var title: String { self == .left ? "Left" : "Right" }
        static let didChangeNotification = Notification.Name("SideExplorerSideDidChange")
        private static let key = "SideExplorerSide"
        static var preferred: Side {
            get { HeronDefaults.store.string(forKey: key).flatMap(Side.init(rawValue:)) ?? .left }
            set {
                HeronDefaults.store.set(newValue.rawValue, forKey: key)
                NotificationCenter.default.post(name: didChangeNotification, object: nil)
            }
        }
    }

    // Host callbacks
    var onOpen: ((URL) -> Void)?
    var onMoved: ((URL, URL) -> Void)?
    var onTrashed: ((URL) -> Void)?
    var onFilesChanged: (() -> Void)?
    var currentFile: (() -> URL?)?
    var onHidden: (() -> Void)?

    private(set) var root: URL?
    private var rootNode: Node?
    /// Loaded folders by path — so a change event finds the one folder to reload.
    private var loadedDirectories: [String: Node] = [:]
    private var gitMarks: [String: GitMark] = [:]
    private var gitGeneration = 0
    private var pendingChanges: Set<String> = []
    private var pendingReload: DispatchWorkItem?
    private weak var hostWindow: NSWindow?
    private var localMonitor: Any?
    private var globalMonitor: Any?
    private var renaming: Node? { didSet { if renaming == nil, oldValue != nil { catchUpAfterRename() } } }
    /// Git's marks arrived while a name was being typed; shown once it's done.
    private var gitMarksWaiting = false

    /// What waited for a rename: the folders changed on disk meanwhile, then git's marks.
    private func catchUpAfterRename() {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.renaming == nil else { return }
            if !self.pendingChanges.isEmpty { self.applyPendingChanges() }
            if self.gitMarksWaiting {
                self.gitMarksWaiting = false
                self.outline.reloadData(forRowIndexes: IndexSet(integersIn: 0..<self.outline.numberOfRows), columnIndexes: IndexSet(integer: 0))
            }
        }
    }

    private lazy var panel: ExplorerHost = {
        let host = ExplorerHost()
        host.wantsLayer = true
        surface.frame = host.bounds
        surface.autoresizingMask = [.width, .height]
        host.addSubview(surface)
        if DS.Surfaces.needsShadow {
            host.shadow = NSShadow()
            host.layer?.shadowOpacity = 0.18
            host.layer?.shadowRadius = 18
            host.layer?.shadowOffset = CGSize(width: 0, height: -4)
        }
        return host
    }()
    private let outline = ExplorerOutlineView()
    private let titleLabel = NSTextField(labelWithString: "")
    private lazy var surface: NSView = makeSurface()

    static let width: CGFloat = 300
    private static let rowHeight: CGFloat = 24

    var isVisible: Bool { panel.superview != nil && !panel.isHidden }

    // MARK: Root and loading

    func setRoot(_ url: URL?) {
        guard url?.standardizedFileURL != root?.standardizedFileURL else { return }
        root = url
        loadedDirectories = [:]
        gitMarks = [:]
        rootNode = url.map { Node(url: $0, isDirectory: true, parent: nil) }
        titleLabel.stringValue = url?.lastPathComponent ?? ""
        outline.reloadData()
    }

    private func children(of node: Node) -> [Node] {
        if let loaded = node.children { return loaded }
        let loaded = Self.listDirectory(node.url).map { Node(url: $0.url, isDirectory: $0.isDirectory, parent: node) }
        node.children = loaded
        loadedDirectories[node.url.path] = node
        return loaded
    }

    /// One directory, the same exclusions as Quick Open and the agent's file tools: `.git`,
    /// the generated/vendored folders nobody browses, and Finder's `.DS_Store`. Dotfiles show.
    nonisolated static func listDirectory(_ url: URL) -> [(url: URL, isDirectory: Bool)] {
        let keys: [URLResourceKey] = [.isDirectoryKey]
        let urls = (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: keys, options: [])) ?? []
        return urls.compactMap { url -> (URL, Bool)? in
            let isDirectory = (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false
            guard ProjectFileAccess.isListed(name: url.lastPathComponent, isDirectory: isDirectory) else { return nil }
            return (url, isDirectory)
        }
        .sorted { a, b in
            if a.1 != b.1 { return a.1 }
            return a.0.lastPathComponent.localizedStandardCompare(b.0.lastPathComponent) == .orderedAscending
        }
    }

    // MARK: Showing

    /// Whether it's showing or on its way in: the panel stays visible while it slides out, and
    /// toggling by that made a quick second press hide it again, or the slide-out's end take
    /// away a panel just shown (2026-10-29).
    private(set) var isShown = false

    func toggle(in window: NSWindow) {
        isShown ? hide() : show(in: window)
    }

    /// Where it sits in `content`: under the top row, above the floating bar, at its side.
    private func frame(in content: NSView) -> NSRect {
        let bounds = content.bounds
        let top = bounds.maxY - ChromeHost.rowHeight - 8
        let bottom = bounds.minY + ChromeHost.barGap + ChromeHost.barHeight + 12
        let x = Side.preferred == .left ? bounds.minX + 10 : bounds.maxX - Self.width - 10
        return NSRect(x: x, y: bottom, width: Self.width, height: max(200, top - bottom))
    }

    /// Slides in from the leading edge, under the top row and above the floating bar.
    func show(in window: NSWindow) {
        guard rootNode != nil, let content = window.contentView else { return }
        isShown = true
        hostWindow = window
        let side = Side.preferred
        let target = frame(in: content)
        panel.autoresizingMask = [.height, side == .left ? .maxXMargin : .minXMargin]
        if panel.superview !== content { content.addSubview(panel, positioned: .above, relativeTo: nil) }
        panel.isHidden = false
        panel.alphaValue = 0
        panel.frame = target.offsetBy(dx: side == .left ? -24 : 24, dy: 0)
        refreshGitStatus()
        revealCurrentFile()
        installDismissMonitors()
        window.makeFirstResponder(outline)
        // In from its edge on the smooth spring; its opacity on the fade, which never springs.
        DS.Motion.fade { panel.animator().alphaValue = 1 }
        DS.Motion.animate(DS.Motion.smooth, { panel.animator().frame = target })
    }

    func hide() {
        removeDismissMonitors()
        guard isShown else { return }
        isShown = false
        let end = panel.frame.offsetBy(dx: Side.preferred == .left ? -20 : 20, dy: 0)
        // Out the way it came, quicker: leaving shouldn't hold the eye.
        DS.Motion.animate(DS.Motion.snappy, { panel.animator().frame = end })
        DS.Motion.fade({ panel.animator().alphaValue = 0 }, completion: { [weak self] in
            guard let self, !self.isShown else { return }
            self.panel.removeFromSuperview()
            self.panel.alphaValue = 1
        })
        if let window = hostWindow, let responder = window.firstResponder as? NSView, responder.isDescendant(of: panel) { window.makeFirstResponder(nil) }
        onHidden?()
    }

    func tearDown() {
        removeDismissMonitors()
        isShown = false
        panel.removeFromSuperview()
    }

    /// Expands down to the file open in the editor and selects it.
    private func revealCurrentFile() {
        guard let file = currentFile?()?.standardizedFileURL, let rootNode, file.path.hasPrefix(rootNode.url.path + "/") else { return }
        var node = rootNode
        let parts = file.path.dropFirst(rootNode.url.path.count + 1).split(separator: "/").map(String.init)
        for (index, part) in parts.enumerated() {
            guard let next = children(of: node).first(where: { $0.name == part }) else { return }
            if index < parts.count - 1 { outline.expandItem(next) }
            node = next
        }
        let row = outline.row(forItem: node)
        guard row >= 0 else { return }
        outline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        outline.scrollRowToVisible(row)
    }

    private func installDismissMonitors() {
        guard localMonitor == nil else { return }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            guard let self else { return event }
            guard self.renaming == nil else { return event }
            let inside = event.window === self.hostWindow && self.panel.superview.map { self.panel.frame.contains($0.convert(event.locationInWindow, from: nil)) } == true
            if !inside { self.hide() }
            return event
        }
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            MainActor.assumeIsolated { self?.hide() }
        }
    }

    private func removeDismissMonitors() {
        if let localMonitor { NSEvent.removeMonitor(localMonitor) }
        if let globalMonitor { NSEvent.removeMonitor(globalMonitor) }
        localMonitor = nil
        globalMonitor = nil
    }

    // MARK: Surface

    private func makeSurface() -> NSView {
        outline.headerView = nil
        outline.style = .sourceList
        outline.selectionHighlightStyle = .sourceList
        outline.backgroundColor = .clear
        outline.rowHeight = Self.rowHeight
        outline.indentationPerLevel = 14
        outline.floatsGroupRows = false
        outline.dataSource = self
        outline.delegate = self
        outline.target = self
        outline.doubleAction = #selector(openSelected)
        // Several at once, ⌘- or ⇧-clicked: opened, revealed, copied or trashed together, and
        // dragged together (the owner, 2026-11-28).
        outline.allowsMultipleSelection = true
        outline.onEscape = { [weak self] in self?.hide() }
        outline.onEnter = { [weak self] in self?.openSelected() }
        outline.onTrash = { [weak self] in self?.trashSelected() }
        outline.registerForDraggedTypes([.fileURL])
        outline.setDraggingSourceOperationMask(.move, forLocal: true)
        let menu = NSMenu()
        menu.delegate = self
        outline.menu = menu
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("name"))
        outline.addTableColumn(column)
        outline.outlineTableColumn = column
        outline.columnAutoresizingStyle = .uniformColumnAutoresizingStyle

        let scroll = NSScrollView()
        scroll.documentView = outline
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.automaticallyAdjustsContentInsets = false
        scroll.translatesAutoresizingMaskIntoConstraints = false

        titleLabel.font = DS.Text.body(.semibold)
        titleLabel.lineBreakMode = .byTruncatingMiddle
        let newFile = Self.headerButton("doc.badge.plus", "New File", #selector(newFileAtRoot), self)
        let newFolder = Self.headerButton("folder.badge.plus", "New Folder", #selector(newFolderAtRoot), self)
        // Two unambiguous glyphs and one overflow menu — the collapse and move-side glyphs read
        // as nothing in particular. Which side the explorer opens on lives in Settings.
        let more = NSButton(image: NSImage(systemSymbolName: "ellipsis.circle", accessibilityDescription: "More")?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 12, weight: .regular)) ?? NSImage(), target: self, action: #selector(showMoreMenu(_:)))
        more.isBordered = false
        more.contentTintColor = .secondaryLabelColor
        more.toolTip = "More"
        more.translatesAutoresizingMaskIntoConstraints = false
        more.widthAnchor.constraint(equalToConstant: 24).isActive = true
        let header = NSStackView(views: [titleLabel, NSView(), newFile, newFolder, more])
        header.orientation = .horizontal
        header.alignment = .centerY
        header.spacing = DS.Spacing.xs
        header.setClippingResistancePriority(.defaultLow, for: .horizontal)
        header.translatesAutoresizingMaskIntoConstraints = false

        let body = NSView()
        body.translatesAutoresizingMaskIntoConstraints = false
        body.addSubview(header)
        body.addSubview(scroll)
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: body.topAnchor, constant: 10),
            header.leadingAnchor.constraint(equalTo: body.leadingAnchor, constant: 16),
            header.trailingAnchor.constraint(equalTo: body.trailingAnchor, constant: -10),
            header.heightAnchor.constraint(equalToConstant: 26),
            scroll.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 6),
            scroll.leadingAnchor.constraint(equalTo: body.leadingAnchor, constant: 6),
            scroll.trailingAnchor.constraint(equalTo: body.trailingAnchor, constant: -6),
            scroll.bottomAnchor.constraint(equalTo: body.bottomAnchor, constant: -8),
        ])

        // The floating panels' one surface: glass over the window's content, now that it's in
        // the window (as a child window it had to use behind-window material).
        let effect = DS.makeFloatingSurface(embedding: body, cornerRadius: 16)
        effect.setAccessibilityElement(true)
        effect.setAccessibilityRole(.group)
        effect.setAccessibilityLabel("Files")
        return effect
    }

    @objc private func showMoreMenu(_ sender: NSButton) {
        let menu = NSMenu()
        for (title, action) in [("Collapse All Folders", #selector(collapseAll)), ("Reveal Project in Finder", #selector(revealRoot))] {
            let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
            item.target = self
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.maxY + 4), in: sender)
    }

    @objc private func revealRoot() {
        guard let root else { return }
        NSWorkspace.shared.activateFileViewerSelecting([root])
    }

    /// The side changed (here or in Settings): move without hiding, so nothing is lost.
    private func sideDidChange() {
        guard isVisible, let content = panel.superview else { return }
        let target = frame(in: content)
        panel.autoresizingMask = [.height, Side.preferred == .left ? .maxXMargin : .minXMargin]
        DS.Motion.animate(DS.Motion.smooth, { panel.animator().frame = target })
    }

    override init() {
        super.init()
        NotificationCenter.default.addObserver(forName: Side.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.sideDidChange() }
        }
    }

    private static func headerButton(_ symbol: String, _ label: String, _ action: Selector, _ target: AnyObject) -> NSButton {
        let button = NSButton(image: NSImage(systemSymbolName: symbol, accessibilityDescription: label)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 12, weight: .regular)) ?? NSImage(), target: target, action: action)
        button.isBordered = false
        button.contentTintColor = .secondaryLabelColor
        button.toolTip = label
        button.translatesAutoresizingMaskIntoConstraints = false
        button.widthAnchor.constraint(equalToConstant: 24).isActive = true
        return button
    }

    // MARK: Data source

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        guard let node = (item as? Node) ?? rootNode else { return 0 }
        return children(of: node).count
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        let node = (item as? Node) ?? rootNode!
        return children(of: node)[index]
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        (item as? Node)?.isDirectory ?? false
    }

    func outlineView(_ outlineView: NSOutlineView, typeSelectStringFor tableColumn: NSTableColumn?, item: Any) -> String? {
        (item as? Node)?.name
    }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let node = item as? Node else { return nil }
        let id = NSUserInterfaceItemIdentifier("explorerRow")
        let cell = outlineView.makeView(withIdentifier: id, owner: self) as? ExplorerCellView ?? ExplorerCellView()
        cell.identifier = id
        cell.configure(name: node.name, icon: icon(for: node), mark: mark(for: node))
        cell.textField?.delegate = self
        return cell
    }

    private func icon(for node: Node) -> NSImage { FileIcon.image(for: node.url, isDirectory: node.isDirectory) }

    // MARK: Git status

    private func mark(for node: Node) -> GitMark? { gitMarks[node.url.path] }

    /// `git status` off the main thread; a file's mark also lands on every folder above it, so a
    /// collapsed folder still says something inside it changed.
    private func refreshGitStatus() {
        guard let root else { return }
        gitGeneration += 1
        let generation = gitGeneration
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let marks = Self.gitMarks(root: root)
            DispatchQueue.main.async {
                guard let self, self.gitGeneration == generation else { return }
                self.gitMarks = marks
                // As above: every row redrawn, the one being renamed with them.
                guard self.renaming == nil else { self.gitMarksWaiting = true; return }
                self.outline.reloadData(forRowIndexes: IndexSet(integersIn: 0..<self.outline.numberOfRows), columnIndexes: IndexSet(integer: 0))
            }
        }
    }

    nonisolated static func gitMarks(root: URL) -> [String: GitMark] {
        guard DeveloperTools.gitInstalled else { return [:] }
        let process = Process()
        process.environment = SpawnEnvironment.current()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["git", "--no-optional-locks", "-C", root.path, "status", "--porcelain=v1", "-z", "--untracked-files=all"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return [:] }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()  // read before waiting
        process.waitUntilExit()
        return parseStatus(data, root: root)
    }

    /// Parses `git status --porcelain=v1 -z`. Renames carry their source as the next field.
    nonisolated static func parseStatus(_ data: Data, root: URL) -> [String: GitMark] {
        var marks: [String: GitMark] = [:]
        let rootPath = root.standardizedFileURL.path
        let fields = data.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
        var index = 0
        while index < fields.count {
            let entry = fields[index]
            index += 1
            guard entry.count > 3 else { continue }
            let code = String(entry.prefix(2))
            let path = String(entry.dropFirst(3))
            if code.first == "R" || code.first == "C" { index += 1 }
            let mark: GitMark
            if code.contains("U") || code == "AA" || code == "DD" { mark = .conflicted }
            else if code == "??" || code.contains("A") { mark = .added }
            else if code.contains("D") { continue }
            else { mark = .modified }
            var url = URL(fileURLWithPath: rootPath).appendingPathComponent(path).standardizedFileURL
            marks[url.path] = mark
            // Every folder above it, stopping at the root. Conflicts outrank the rest.
            while true {
                url = url.deletingLastPathComponent()
                guard url.path.count > rootPath.count else { break }
                // A folder takes its contents' mark: green when everything in it is new, amber
                // once the contents are mixed; a conflict anywhere inside wins.
                switch (marks[url.path], mark) {
                case (.conflicted?, _): break
                case (_, .conflicted): marks[url.path] = .conflicted
                case (nil, _): marks[url.path] = mark
                case (let existing?, _) where existing != mark: marks[url.path] = .modified
                default: break
                }
            }
        }
        return marks
    }

    // MARK: Changes on disk

    /// From the project watcher: reload only the folders these paths live in, keeping what's
    /// expanded and selected.
    func filesChanged(_ urls: [URL]) {
        guard rootNode != nil else { return }
        for url in urls { pendingChanges.insert(url.standardizedFileURL.deletingLastPathComponent().path) }
        pendingReload?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.applyPendingChanges() }
        pendingReload = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: item)
    }

    private func applyPendingChanges() {
        // Not under a name being typed: reloading its folder made its row again, which ended the
        // rename at "untitled" a moment after New File (the watcher saw the new file; the owner,
        // 2026-11-29). Done once the rename ends.
        guard renaming == nil else { return }
        let folders = pendingChanges
        pendingChanges = []
        for path in folders {
            guard let node = loadedDirectories[path] else { continue }  // never expanded: nothing to redo
            reload(node)
        }
        if isVisible { refreshGitStatus() }
    }

    /// Re-reads one folder, reusing the nodes that are still there so expansion survives.
    private func reload(_ node: Node) {
        let existing = Dictionary((node.children ?? []).map { ($0.url.path, $0) }, uniquingKeysWith: { a, _ in a })
        let selected = outline.item(atRow: outline.selectedRow) as? Node
        node.children = Self.listDirectory(node.url).map { entry in
            existing[entry.url.standardizedFileURL.path] ?? Node(url: entry.url, isDirectory: entry.isDirectory, parent: node)
        }
        for gone in Set(existing.keys).subtracting(node.children!.map(\.url.path)) { loadedDirectories.removeValue(forKey: gone) }
        outline.reloadItem(node === rootNode ? nil : node, reloadChildren: true)
        if let selected {
            let row = outline.row(forItem: selected)
            if row >= 0 { outline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false) }
        }
    }

    // MARK: Actions

    private var clickedNode: Node? { outline.clickedRow >= 0 ? outline.item(atRow: outline.clickedRow) as? Node : nil }
    private var selectedNodes: [Node] { outline.selectedRowIndexes.compactMap { outline.item(atRow: $0) as? Node } }
    /// What a menu or key acts on: the selection when the click was inside it, else the one clicked.
    private var actionNodes: [Node] {
        guard let clicked = clickedNode else { return selectedNodes }
        return outline.selectedRowIndexes.contains(outline.clickedRow) ? selectedNodes : [clicked]
    }

    @objc private func openSelected() {
        let nodes = selectedNodes
        if nodes.count == 1, let node = nodes.first, node.isDirectory {
            outline.isItemExpanded(node) ? outline.collapseItem(node) : outline.expandItem(node)
            return
        }
        let files = nodes.filter { !$0.isDirectory }
        guard !files.isEmpty else { return }
        for file in files { onOpen?(file.url) }
        hide()
    }

    // MARK: Testing

    /// New File, then a name typed into it, as the person does.
    func newFileForTesting(named name: String) {
        create(folder: false, in: rootNode)
        finishRenameForTesting(name)
    }
    /// New File, its name not yet typed.
    func startNewFileForTesting() { create(folder: false, in: rootNode) }
    var isRenamingForTesting: Bool { renaming != nil }
    /// The name typed and Return pressed.
    func finishRenameForTesting(_ name: String) {
        guard let node = renaming else { return }
        let row = outline.row(forItem: node)
        guard row >= 0, let field = (outline.view(atColumn: 0, row: row, makeIfNecessary: true) as? ExplorerCellView)?.textField else { return }
        field.stringValue = name
        controlTextDidEndEditing(Notification(name: NSControl.textDidEndEditingNotification, object: field))
    }
    /// Whether the named row's text takes clicks itself (it mustn't, outside a rename).
    func nameTakesClicksForTesting(_ name: String) -> Bool {
        guard let row = (0..<outline.numberOfRows).first(where: { (outline.item(atRow: $0) as? Node)?.name == name }) else { return false }
        let field = (outline.view(atColumn: 0, row: row, makeIfNecessary: true) as? ExplorerCellView)?.textField
        return field?.isSelectable == true || field?.isEditable == true
    }
    /// The rows named, selected, then opened as a double-click would.
    func openForTesting(_ names: [String]) {
        let rows = (0..<outline.numberOfRows).filter { names.contains((outline.item(atRow: $0) as? Node)?.name ?? "") }
        outline.selectRowIndexes(IndexSet(rows), byExtendingSelection: false)
        openSelected()
    }

    @objc private func collapseAll() { outline.collapseItem(nil, collapseChildren: true) }
    @objc private func newFileAtRoot() { create(folder: false, in: rootNode) }
    @objc private func newFolderAtRoot() { create(folder: true, in: rootNode) }

    /// Finder's way: make "untitled", then rename it in place.
    private func create(folder: Bool, in parent: Node?) {
        guard let parent = parent ?? rootNode else { return }
        let base = folder ? "untitled folder" : "untitled"
        var url = parent.url.appendingPathComponent(base)
        var counter = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = parent.url.appendingPathComponent("\(base) \(counter)")
            counter += 1
        }
        do {
            if folder { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false) }
            else if !FileManager.default.createFile(atPath: url.path, contents: Data()) { throw CocoaError(.fileWriteUnknown) }
        } catch {
            present(error, "Couldn't create \(folder ? "folder" : "file")")
            return
        }
        if parent !== rootNode { outline.expandItem(parent) }
        reload(parent)
        onFilesChanged?()
        if let node = parent.children?.first(where: { $0.url.path == url.standardizedFileURL.path }) { beginRename(node) }
    }

    private func beginRename(_ node: Node) {
        let row = outline.row(forItem: node)
        guard row >= 0, let cell = outline.view(atColumn: 0, row: row, makeIfNecessary: true) as? ExplorerCellView, let field = cell.textField else { return }
        outline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        outline.scrollRowToVisible(row)
        renaming = node
        field.isEditable = true
        hostWindow?.makeFirstResponder(field)
        // Select the name without its extension, as Finder does.
        let name = node.name as NSString
        let stem = node.isDirectory || name.pathExtension.isEmpty ? name.length : name.length - name.pathExtension.count - 1
        field.currentEditor()?.selectedRange = NSRange(location: 0, length: stem)
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        guard let field = notification.object as? NSTextField, let node = renaming else { return }
        renaming = nil
        // Not selectable either: making it editable made it selectable, and left so, its row's
        // clicks went to the name's text, and a double-click on a new file opened nothing (the
        // owner, 2026-11-28).
        field.isEditable = false
        field.isSelectable = false
        let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        hostWindow?.makeFirstResponder(outline)
        guard !name.isEmpty, name != node.name, !name.contains("/") else { field.stringValue = node.name; return }
        move(node, to: node.url.deletingLastPathComponent().appendingPathComponent(name))
    }

    private func move(_ node: Node, to destination: URL) {
        let source = node.url
        do {
            try FileManager.default.moveItem(at: source, to: destination)
        } catch {
            present(error, "Couldn't move \u{201C}\(node.name)\u{201D}")
            outline.reloadItem(node)
            return
        }
        onMoved?(source, destination)
        let destinationFolder = loadedDirectories[destination.deletingLastPathComponent().standardizedFileURL.path]
        if let from = node.parent { reload(from) }
        if let destinationFolder, destinationFolder !== node.parent { reload(destinationFolder) }
        onFilesChanged?()
        if let moved = loadedDirectories[destination.deletingLastPathComponent().standardizedFileURL.path]?.children?.first(where: { $0.url.path == destination.standardizedFileURL.path }) {
            let row = outline.row(forItem: moved)
            if row >= 0 { outline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false) }
        }
    }

    private func trashSelected() { trash(actionNodes) }

    private func trash(_ chosen: [Node]) {
        // A file inside a chosen folder goes with the folder.
        let nodes = chosen.filter { node in !chosen.contains { $0 !== node && node.url.path.hasPrefix($0.url.path + "/") } }
        guard nodes.count > 1 else { if let only = nodes.first { trashOne(only) }; return }
        guard let window = hostWindow, let first = nodes.first else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Move \(nodes.count) items to the Trash?"
        alert.informativeText = nodes.contains(where: \.isDirectory) ? "Folders go with everything inside them." : "These files will be moved to the Trash."
        alert.addButton(withTitle: "Move to Trash")
        alert.addButton(withTitle: "Cancel")
        renaming = first  // keep the panel open while the sheet is up
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self else { return }
            self.renaming = nil
            guard response == .alertFirstButtonReturn else { return }
            var parents: [Node] = []
            for node in nodes {
                do {
                    try FileManager.default.trashItem(at: node.url, resultingItemURL: nil)
                } catch {
                    self.present(error, "Couldn't move \u{201C}\(node.name)\u{201D} to the Trash")
                    continue
                }
                self.onTrashed?(node.url)
                if let parent = node.parent, !parents.contains(where: { $0 === parent }) { parents.append(parent) }
            }
            parents.forEach(self.reload)
            self.onFilesChanged?()
        }
    }

    private func trashOne(_ node: Node) {
        guard let window = hostWindow else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Move \u{201C}\(node.name)\u{201D} to the Trash?"
        alert.informativeText = node.isDirectory ? "This folder and everything inside it will be moved to the Trash." : "This file will be moved to the Trash."
        alert.addButton(withTitle: "Move to Trash")
        alert.addButton(withTitle: "Cancel")
        renaming = node  // keep the panel open while the sheet is up
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self else { return }
            self.renaming = nil
            guard response == .alertFirstButtonReturn else { return }
            do {
                try FileManager.default.trashItem(at: node.url, resultingItemURL: nil)
            } catch {
                self.present(error, "Couldn't move \u{201C}\(node.name)\u{201D} to the Trash")
                return
            }
            self.onTrashed?(node.url)
            if let parent = node.parent { self.reload(parent) }
            self.onFilesChanged?()
        }
    }

    private func present(_ error: Error, _ message: String) {
        guard let window = hostWindow else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = message
        alert.informativeText = error.localizedDescription
        alert.addButton(withTitle: "OK")
        alert.beginSheetModal(for: window)
    }

    // MARK: Context menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let several = actionNodes
        if several.count > 1 {
            func add(_ title: String, _ action: @escaping () -> Void) { menu.addItem(ClosureMenuItem(title: title, action: action)) }
            let files = several.filter { !$0.isDirectory }
            if !files.isEmpty {
                add("Open \(files.count) Files") { [weak self] in
                    guard let self else { return }
                    for file in files { self.onOpen?(file.url) }
                    self.hide()
                }
            }
            add("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting(several.map(\.url)) }
            add("Copy Paths") { Self.copy(several.map(\.url.path).joined(separator: "\n")) }
            menu.addItem(.separator())
            // In the folder of the one clicked, as with a single file.
            let folder = (clickedNode ?? several.first).flatMap { $0.isDirectory ? $0 : $0.parent } ?? rootNode
            add("New File") { [weak self] in self?.create(folder: false, in: folder) }
            add("New Folder") { [weak self] in self?.create(folder: true, in: folder) }
            menu.addItem(.separator())
            add("Move \(several.count) Items to Trash") { [weak self] in self?.trash(several) }
            return
        }
        let node = clickedNode
        let folder = node.flatMap { $0.isDirectory ? $0 : $0.parent } ?? rootNode
        func add(_ title: String, _ action: @escaping () -> Void) {
            let item = ClosureMenuItem(title: title, action: action)
            menu.addItem(item)
        }
        if let node {
            add(node.isDirectory ? "Expand" : "Open") { [weak self] in
                guard let self else { return }
                if node.isDirectory { self.outline.expandItem(node) } else { self.onOpen?(node.url); self.hide() }
            }
            add("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([node.url]) }
            add("Copy Path") { Self.copy(node.url.path) }
            if let root = rootNode {
                add("Copy Relative Path") { Self.copy(String(node.url.path.dropFirst(root.url.path.count + 1))) }
            }
            menu.addItem(.separator())
        }
        add("New File") { [weak self] in self?.create(folder: false, in: folder) }
        add("New Folder") { [weak self] in self?.create(folder: true, in: folder) }
        if let node {
            menu.addItem(.separator())
            add("Rename") { [weak self] in self?.beginRename(node) }
            add("Move to Trash") { [weak self] in
                guard let self else { return }
                let row = self.outline.row(forItem: node)
                if row >= 0 { self.outline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false) }
                self.trashSelected()
            }
        }
    }

    private static func copy(_ string: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(string, forType: .string)
    }

    // MARK: Drag to move

    func outlineView(_ outlineView: NSOutlineView, pasteboardWriterForItem item: Any) -> NSPasteboardWriting? {
        (item as? Node)?.url as NSURL?
    }

    func outlineView(_ outlineView: NSOutlineView, validateDrop info: NSDraggingInfo, proposedItem item: Any?, proposedChildIndex index: Int) -> NSDragOperation {
        guard info.draggingSource as? NSOutlineView === outline else { return [] }
        // Drop onto a folder (or the root), never between rows: position within a folder is
        // alphabetical, not the user's.
        var target = (item as? Node) ?? rootNode
        if let node = target, !node.isDirectory { target = node.parent }
        guard let folder = target else { return [] }
        outlineView.setDropItem(folder === rootNode ? nil : folder, dropChildIndex: NSOutlineViewDropOnItemIndex)
        let sources = Self.draggedURLs(info)
        let valid = sources.allSatisfy { source in
            source.deletingLastPathComponent().standardizedFileURL != folder.url && !folder.url.path.hasPrefix(source.path + "/") && folder.url != source.standardizedFileURL
        }
        return valid && !sources.isEmpty ? .move : []
    }

    func outlineView(_ outlineView: NSOutlineView, acceptDrop info: NSDraggingInfo, item: Any?, childIndex index: Int) -> Bool {
        guard let folder = (item as? Node) ?? rootNode else { return false }
        var moved = false
        for source in Self.draggedURLs(info) {
            let node = findNode(for: source)
            let destination = folder.url.appendingPathComponent(source.lastPathComponent)
            if let node { move(node, to: destination); moved = true }
        }
        if moved { reload(folder) }
        return moved
    }

    private static func draggedURLs(_ info: NSDraggingInfo) -> [URL] {
        (info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []).map(\.standardizedFileURL)
    }

    private func findNode(for url: URL) -> Node? {
        loadedDirectories[url.deletingLastPathComponent().path]?.children?.first { $0.url.path == url.path }
    }
}

/// A menu item that runs a closure — the explorer's context menu is rebuilt per click.
private final class ClosureMenuItem: NSMenuItem {
    private let handler: () -> Void
    init(title: String, action handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(run), keyEquivalent: "")
        target = self
    }
    required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    @objc private func run() { handler() }
}

/// Icon, name, and a git letter trailing when the file (or something inside the folder) changed.
/// Letters, not dots: a dot means an agent's state, and one in the explorer read as one
/// (Direction 03 §3.1).
private final class ExplorerCellView: NSTableCellView {
    private let dot = NSTextField(labelWithString: "")

    init() {
        super.init(frame: .zero)
        let icon = NSImageView()
        let text = NSTextField(labelWithString: "")
        text.font = DS.Text.body()
        text.lineBreakMode = .byTruncatingMiddle
        text.cell?.usesSingleLineMode = true
        text.isEditable = false
        text.focusRingType = .none
        for view in [icon, text] as [NSView] { view.translatesAutoresizingMaskIntoConstraints = false; addSubview(view) }
        dot.font = DS.Text.code(11, weight: .semibold)
        dot.translatesAutoresizingMaskIntoConstraints = false
        dot.setContentCompressionResistancePriority(.required, for: .horizontal)
        addSubview(dot)
        imageView = icon
        textField = text
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 16), icon.heightAnchor.constraint(equalToConstant: 16),
            text.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 6),
            text.centerYAnchor.constraint(equalTo: centerYAnchor),
            text.trailingAnchor.constraint(lessThanOrEqualTo: dot.leadingAnchor, constant: -6),
            dot.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            dot.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(name: String, icon: NSImage, mark: FileExplorer.GitMark?) {
        textField?.stringValue = name
        textField?.isEditable = false
        imageView?.image = icon
        // The diff's colours, never the status ones: amber would read as "needs you".
        switch mark {
        case .added: dot.stringValue = "A"; dot.textColor = DiffBody.addedText
        case .modified: dot.stringValue = "M"; dot.textColor = .secondaryLabelColor
        case .conflicted: dot.stringValue = "U"; dot.textColor = DiffBody.removedText
        case nil: dot.stringValue = ""
        }
        dot.toolTip = mark.map { m -> String in
            switch m { case .added: return "New"; case .modified: return "Modified"; case .conflicted: return "Conflicted" }
        }
        dot.isHidden = mark == nil
        let spoken = mark.map { m -> String in
            switch m { case .added: return "new"; case .modified: return "modified"; case .conflicted: return "conflicted" }
        }
        setAccessibilityLabel(spoken.map { "\(name), \($0)" } ?? name)
    }
}

/// Side's file-type icons, for the explorer, Quick Open and search results: a code file is a
/// soft tile in its language's colour carrying the language's letters (TS, PY) or a symbol
/// (braces for JSON, a table for a sheet); a folder is a tinted folder; anything else is a
/// quiet page, so the files you work in stand out. Drawn, never a product's logo.
enum FileIcon {
    enum Glyph: Equatable {
        case letters(String)
        case symbol(String)
    }

    struct Style {
        let glyph: Glyph
        let color: NSColor
        /// A tile behind the glyph; plain files and folders go without.
        let tiled: Bool
    }

    private typealias C = DS.Color.FileType
    private static func letters(_ text: String, _ color: NSColor) -> Style { Style(glyph: .letters(text), color: color, tiled: true) }
    private static func symbol(_ name: String, _ color: NSColor) -> Style { Style(glyph: .symbol(name), color: color, tiled: true) }

    static let folder = Style(glyph: .symbol("folder.fill"), color: C.folder, tiled: false)
    static let plain = Style(glyph: .symbol("doc"), color: C.plain, tiled: false)

    /// Whole names first (package.json, Dockerfile, .env.local), then the extension.
    static func style(forName name: String, isDirectory: Bool) -> Style {
        if isDirectory { return folder }
        let lower = name.lowercased()
        switch lower {
        case "package.swift": return symbol("swift", C.swift)
        case "package.json", "package-lock.json", "pnpm-workspace.yaml", "bun.lockb": return symbol("shippingbox", C.ruby)
        case "dockerfile", "containerfile", "docker-compose.yml", "docker-compose.yaml", "compose.yml", "compose.yaml": return symbol("shippingbox", C.typescript)
        case "makefile", "gnumakefile", "justfile", "rakefile", "gemfile": return symbol("hammer", C.config)
        case ".gitignore", ".gitattributes", ".gitmodules", ".gitkeep": return symbol("arrow.triangle.branch", C.git)
        case "license", "license.md", "license.txt", "copying", "notice": return symbol("checkmark.seal", C.data)
        case "tsconfig.json", "jsconfig.json": return letters("TS", C.typescript)
        default: break
        }
        if lower == ".env" || lower.hasPrefix(".env.") { return symbol("key", C.secret) }
        if lower.hasPrefix("readme") { return symbol("book", C.markdown) }
        if lower.hasSuffix(".lock") || lower.hasSuffix("-lock.json") || lower.hasSuffix(".lockb") { return symbol("lock", C.config) }
        guard let dot = lower.lastIndex(of: "."), dot != lower.startIndex else { return plain }
        return style(forExtension: String(lower[lower.index(after: dot)...]))
    }

    static func style(forExtension ext: String) -> Style {
        switch ext {
        case "swift": return symbol("swift", C.swift)
        case "ts", "mts", "cts": return letters("TS", C.typescript)
        case "tsx": return letters("TSX", C.typescript)
        case "js", "mjs", "cjs": return letters("JS", C.javascript)
        case "jsx": return letters("JSX", C.javascript)
        case "py", "pyi", "ipynb": return letters("PY", C.python)
        case "rs": return letters("RS", C.rust)
        case "go": return letters("GO", C.go)
        case "rb", "erb": return letters("RB", C.ruby)
        case "java": return letters("JV", C.java)
        case "kt", "kts": return letters("KT", C.kotlin)
        case "cs": return letters("C#", C.csharp)
        case "c": return letters("C", C.cFamily)
        case "h": return letters("H", C.cFamily)
        case "cpp", "cc", "cxx", "hpp", "hh", "hxx": return letters("C++", C.cFamily)
        case "m", "mm": return letters("OC", C.cFamily)
        case "php": return letters("PHP", C.php)
        case "lua": return letters("LUA", C.cFamily)
        case "zig": return letters("ZIG", C.data)
        case "dart": return letters("DT", C.typescript)
        case "ex", "exs", "heex": return letters("EX", C.kotlin)
        case "hs": return letters("HS", C.kotlin)
        case "scala", "sc": return letters("SC", C.ruby)
        case "svelte": return letters("S", C.svelte)
        case "vue": return letters("V", C.vue)
        case "astro": return letters("A", C.astro)
        case "html", "htm", "xhtml": return symbol("chevron.left.forwardslash.chevron.right", C.html)
        case "xml", "xib", "storyboard", "svg": return symbol("chevron.left.forwardslash.chevron.right", C.config)
        case "css": return symbol("paintbrush.pointed", C.css)
        case "scss", "sass", "less": return symbol("paintbrush.pointed", C.sass)
        case "json", "jsonc", "json5", "jsonl": return symbol("curlybraces", C.data)
        case "yaml", "yml": return symbol("list.bullet.indent", C.ruby)
        case "toml", "ini", "cfg", "conf", "plist", "xcconfig", "entitlements", "editorconfig", "properties": return symbol("gearshape", C.config)
        case "sql", "sqlite", "db", "prisma": return symbol("cylinder", C.data)
        case "graphql", "gql", "proto": return symbol("point.3.connected.trianglepath.dotted", C.media)
        case "md", "markdown", "mdx", "rst": return letters("M↓", C.markdown)
        case "tex", "ltx", "sty", "cls", "bib": return letters("TEX", C.tex)
        case "sh", "bash", "zsh", "fish", "command": return symbol("terminal", C.shell)
        case "csv", "tsv", "tab", "xlsx", "xls", "numbers": return symbol("tablecells", C.sheet)
        case "png", "jpg", "jpeg", "gif", "bmp", "tiff", "tif", "heic", "webp", "ico", "icns": return symbol("photo", C.image)
        case "mp4", "mov", "m4v", "webm", "mkv": return symbol("film", C.media)
        case "mp3", "wav", "aiff", "m4a", "flac", "ogg": return symbol("waveform", C.media)
        case "ttf", "otf", "woff", "woff2": return symbol("textformat", C.config)
        case "pdf": return symbol("doc.richtext", C.document)
        case "zip", "tar", "gz", "tgz", "bz2", "xz", "7z", "dmg", "pkg": return symbol("archivebox", C.archive)
        case "pem", "key", "crt", "cer", "p12": return symbol("key", C.secret)
        case "lock": return symbol("lock", C.config)
        case "patch", "diff": return symbol("plusminus", C.shell)
        default: return plain
        }
    }

    @MainActor private static var cache: [String: NSImage] = [:]

    /// The icon for a file or folder, `size` points square. The image draws itself each time
    /// it's shown, so it follows the view's light or dark appearance.
    @MainActor static func image(for url: URL, isDirectory: Bool, size: CGFloat = 16) -> NSImage {
        let style = style(forName: url.lastPathComponent, isDirectory: isDirectory)
        let key = "\(style.glyph)|\(size)|\(style.tiled)|\(ObjectIdentifier(style.color))"
        if let cached = cache[key] { return cached }
        let image = draw(style, size: size)
        cache[key] = image
        return image
    }

    static func draw(_ style: Style, size: CGFloat) -> NSImage {
        let image = NSImage(size: NSSize(width: size, height: size), flipped: false) { bounds in
            let scale = bounds.width / 16
            if style.tiled {
                let tile = NSBezierPath(roundedRect: bounds.insetBy(dx: 1 * scale, dy: 1 * scale), xRadius: 3.5 * scale, yRadius: 3.5 * scale)
                style.color.withAlphaComponent(0.2).setFill()
                tile.fill()
            }
            switch style.glyph {
            case .letters(let text):
                let fontSize = (text.count >= 3 ? 6 : text.count == 2 ? 7.4 : 9) * scale
                let attributes: [NSAttributedString.Key: Any] = [.font: DS.Text.iconMonogram(fontSize), .foregroundColor: style.color, .kern: -0.2 * scale]
                let string = NSAttributedString(string: text, attributes: attributes)
                let measured = string.size()
                string.draw(at: NSPoint(x: bounds.midX - measured.width / 2, y: bounds.midY - measured.height / 2 + 0.25 * scale))
            case .symbol(let name):
                let pointSize = (style.tiled ? 8.5 : 12) * scale
                let configuration = NSImage.SymbolConfiguration(pointSize: pointSize, weight: style.tiled ? .bold : .regular)
                    .applying(NSImage.SymbolConfiguration(paletteColors: [style.color]))
                guard let glyph = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(configuration) else { return true }
                let fitted = min(1, (bounds.width - (style.tiled ? 5 : 1) * scale) / max(glyph.size.width, glyph.size.height))
                let glyphSize = NSSize(width: glyph.size.width * fitted, height: glyph.size.height * fitted)
                glyph.draw(in: NSRect(x: bounds.midX - glyphSize.width / 2, y: bounds.midY - glyphSize.height / 2, width: glyphSize.width, height: glyphSize.height))
            }
            return true
        }
        return image
    }
}
