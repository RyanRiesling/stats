import Cocoa
import Kit

final class SpaceAnalyzerWindow: NSWindowController, NSWindowDelegate, NSOutlineViewDelegate, NSOutlineViewDataSource {
    private let path = NSTextField(string: "/")
    private let hidden = NSButton(checkboxWithTitle: localizedString("Include hidden files and folders"), target: nil, action: nil)
    private let outline = NSOutlineView()
    private let status = NSTextField(labelWithString: "")
    private let spinner = NSProgressIndicator()
    private let scanButton = NSButton()
    private let revealButton = NSButton()
    private let queue = OperationQueue()
    private var operation: BlockOperation?
    private var result: SpaceScan?
    private var sortedChildren = [ObjectIdentifier: [SpaceEntry]]()

    init() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 540),
                              styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: true)
        super.init(window: window)
        window.title = localizedString("Disk space analyzer")
        window.minSize = NSSize(width: 620, height: 340)
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
        window.setFrameAutosaveName("DiskSpaceAnalyzer")
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .utility

        let choose = NSButton(title: localizedString("Choose folder…"), target: self, action: #selector(chooseFolder))
        path.placeholderString = "/"
        path.setAccessibilityLabel(localizedString("Folder path"))
        path.target = self
        path.action = #selector(submitPath)
        scanButton.title = localizedString("Scan")
        scanButton.target = self
        scanButton.action = #selector(toggleScan)
        hidden.state = Store.shared.bool(key: "Disk_scanHidden", defaultValue: true) ? .on : .off
        hidden.target = self
        hidden.action = #selector(saveHiddenSetting)
        revealButton.title = localizedString("Reveal in Finder")
        revealButton.target = self
        revealButton.action = #selector(revealSelection)
        revealButton.isEnabled = false

        let scroll = NSScrollView()
        scroll.documentView = outline
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        outline.dataSource = self
        outline.delegate = self
        outline.usesAlternatingRowBackgroundColors = true
        outline.target = self
        outline.doubleAction = #selector(openRow)
        addColumn("name", title: "Name", width: 325, ascending: true)
        addColumn("bytes", title: "Disk space", width: 130, ascending: false)
        addColumn("share", title: "Share of folder", width: 100, ascending: nil)
        addColumn("modified", title: "Date modified", width: 170, ascending: false)
        outline.outlineTableColumn = outline.tableColumns.first
        outline.sortDescriptors = [NSSortDescriptor(key: "bytes", ascending: false)]

        let toolbar = NSStackView(views: [path, choose, scanButton])
        let options = NSStackView(views: [hidden, NSView(), revealButton])
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        status.lineBreakMode = .byTruncatingMiddle
        let footer = NSStackView(views: [spinner, status, NSView()])
        let stack = NSStackView(views: [toolbar, options, scroll, footer])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        guard let content = window.contentView else { return }
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 12),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -12)
        ] + [toolbar, options, scroll, footer].map { $0.widthAnchor.constraint(equalTo: stack.widthAnchor) })
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func present() {
        showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        stopScan()
        clearResults()
        status.stringValue = ""
    }

    @objc private func saveHiddenSetting() {
        Store.shared.set(key: "Disk_scanHidden", value: hidden.state == .on)
    }

    @objc private func chooseFolder() {
        guard let window else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.showsHiddenFiles = true
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url, let self else { return }
            self.path.stringValue = url.path
            self.startScan()
        }
    }

    @objc private func submitPath() { startScan() }

    @objc private func toggleScan() {
        if operation == nil {
            startScan()
        } else {
            stopScan()
            status.stringValue = localizedString("Scan cancelled.")
        }
    }

    private func stopScan() {
        operation?.cancel()
        operation = nil
        spinner.stopAnimation(nil)
        scanButton.title = localizedString("Scan")
        hidden.isEnabled = true
    }

    private func clearResults() {
        result = nil
        sortedChildren.removeAll()
        outline.reloadData()
        revealButton.isEnabled = false
    }

    private func startScan() {
        stopScan()
        clearResults()
        let expanded = (path.stringValue as NSString).expandingTildeInPath
        guard expanded.hasPrefix("/") else {
            status.stringValue = localizedString("Enter an absolute folder path.")
            return
        }
        let folder = URL(fileURLWithPath: expanded).resolvingSymlinksInPath().standardizedFileURL.path
        let includeHidden = hidden.state == .on
        hidden.isEnabled = false
        spinner.startAnimation(nil)
        status.stringValue = localizedString("Scanning %0", folder)
        scanButton.title = localizedString("Cancel")

        let work = BlockOperation()
        operation = work
        work.addExecutionBlock { [weak self, weak work] in
            guard let work, !work.isCancelled else { return }
            let scanned = Result {
                try SpaceScanner.scan(folder, includeHidden: includeHidden, cancelled: { work.isCancelled }) { count in
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.operation === work else { return }
                        self.status.stringValue = localizedString("Scanned %0 items in %1", String(count), folder)
                    }
                }
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.operation === work else { return }
                self.stopScan()
                switch scanned {
                case .success(let scan):
                    self.result = scan
                    self.outline.reloadData()
                    self.outline.expandItem(scan.root)
                    self.status.stringValue = localizedString("%0 files · %1 folders · %2 unreadable",
                                                               String(scan.files), String(scan.folders), String(scan.unreadable))
                case .failure(let error):
                    self.status.stringValue = error.localizedDescription
                }
                self.status.toolTip = self.status.stringValue
            }
        }
        queue.addOperation(work)
    }

    private func addColumn(_ key: String, title: String, width: CGFloat, ascending: Bool?) {
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(key))
        column.title = localizedString(title)
        column.width = width
        if let ascending { column.sortDescriptorPrototype = NSSortDescriptor(key: key, ascending: ascending) }
        outline.addTableColumn(column)
    }

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        if let node = item as? SpaceEntry { return node.children?.count ?? 0 }
        return result == nil ? 0 : 1
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        (item as? SpaceEntry)?.children?.isEmpty == false
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        guard let node = item as? SpaceEntry else { return result!.root }
        let id = ObjectIdentifier(node)
        if let children = sortedChildren[id] { return children[index] }
        let descriptor = outline.sortDescriptors.first
        let ascending = descriptor?.ascending ?? false
        let children = (node.children ?? []).sorted { a, b in
            switch descriptor?.key {
            case "bytes" where a.bytes != b.bytes:
                return ascending ? a.bytes < b.bytes : a.bytes > b.bytes
            case "modified" where a.modified != b.modified:
                let first = a.modified ?? .distantPast
                let second = b.modified ?? .distantPast
                return ascending ? first < second : first > second
            default:
                let order = a.name.localizedStandardCompare(b.name)
                return descriptor?.key == "name" && !ascending ? order == .orderedDescending : order == .orderedAscending
            }
        }
        sortedChildren[id] = children
        return children[index]
    }

    func outlineView(_ outlineView: NSOutlineView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
        sortedChildren.removeAll()
        outline.reloadData()
    }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let column = tableColumn, let entry = item as? SpaceEntry else { return nil }
        let id = column.identifier
        if id.rawValue == "share" {
            let bar = outline.makeView(withIdentifier: id, owner: self) as? NSProgressIndicator ?? NSProgressIndicator()
            bar.identifier = id
            bar.isIndeterminate = false
            bar.controlSize = .small
            let total = (outline.parent(forItem: entry) as? SpaceEntry)?.bytes ?? entry.bytes
            bar.doubleValue = total > 0 ? 100 * Double(entry.bytes) / Double(total) : 0
            return bar
        }

        let label = outline.makeView(withIdentifier: id, owner: self) as? NSTextField ?? NSTextField(labelWithString: "")
        label.identifier = id
        label.lineBreakMode = .byTruncatingMiddle
        switch id.rawValue {
        case "name": label.stringValue = entry.name
        case "modified": label.stringValue = entry.modified.map { $0.formatted(date: .numeric, time: .shortened) } ?? "—"
        default:
            switch entry.note {
            case .unreadable: label.stringValue = localizedString("Unreadable")
            case .anotherVolume: label.stringValue = localizedString("Other volume")
            case .alreadyCounted: label.stringValue = localizedString("Counted elsewhere")
            case nil: label.stringValue = ByteCountFormatter.string(fromByteCount: entry.bytes, countStyle: .file)
            }
        }
        label.toolTip = label.stringValue
        return label
    }

    func outlineViewSelectionDidChange(_ notification: Notification) {
        revealButton.isEnabled = outline.selectedRow >= 0
    }

    private func reveal(_ entry: SpaceEntry) {
        var parts = [entry.name]
        var parent = outline.parent(forItem: entry) as? SpaceEntry
        while let node = parent {
            parts.append(node.name)
            parent = outline.parent(forItem: node) as? SpaceEntry
        }
        let url = URL(fileURLWithPath: NSString.path(withComponents: parts.reversed()))
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    @objc private func revealSelection() {
        guard outline.selectedRow >= 0 else { return }
        if let entry = outline.item(atRow: outline.selectedRow) as? SpaceEntry { reveal(entry) }
    }

    @objc private func openRow() {
        guard outline.clickedRow >= 0, let entry = outline.item(atRow: outline.clickedRow) as? SpaceEntry else { return }
        if outline.isExpandable(entry) {
            if outline.isItemExpanded(entry) { outline.collapseItem(entry) } else { outline.expandItem(entry) }
        } else {
            reveal(entry)
        }
    }
}
