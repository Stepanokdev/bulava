import AppKit
import Observation
import SwiftUI

/// What a row can ask for. The cells hold no model: they call these with the ids they were given,
/// and the list reads the model again when it changes — never from inside a cell.
@MainActor
struct SidebarActions {
    let model: AppModel
    /// Changes a fold and rebuilds the rows at once (folds are the list's, not the model's).
    let fold: (_ change: (inout SidebarFolds) -> Void) -> Void
    let toggleProducts: () -> Void

    func openProduct(_ id: UUID) { model.open(product: id) }
    func newProduct() { model.beginNewProduct() }
    func newChat(in productID: UUID) { model.newChat(in: productID) }
    func togglePin(product id: UUID) { model.products.togglePin(id) }
    func rename(product id: UUID) {
        if let product = model.products.product(id: id) { model.beginRenaming(product) }
    }
    func remove(product id: UUID) {
        if let product = model.products.product(id: id) { model.askToRemoveProduct(product) }
    }

    func openChat(_ id: UUID) {
        if let chat = model.conversations.chat(id: id) { model.openChat(chat) }
    }
    func togglePin(chat id: UUID) { model.conversations.togglePinned(id) }
    func rename(chat id: UUID) {
        if let chat = model.conversations.chat(id: id) { model.beginRenamingChat(chat) }
    }
    func makeAutomation(fromChat id: UUID) { model.automationEditor = .fromChat(id) }
    /// What the archive question says under its title, read when it is asked.
    func archiveMessage(chat id: UUID) -> String {
        var parts = [String(localized: "The chat moves to Archives in this product. Nothing is deleted: you can read it there and unarchive it at any time.")]
        if model.directPhase(for: id).isActive {
            parts.append(String(localized: "The work in it keeps running."))
        }
        return parts.joined(separator: " ")
    }
    /// The chat as it is now, if it is still there and still not archived: the question was asked
    /// about a row that may have been reused or moved since.
    func archivable(chat id: UUID) -> Chat? {
        guard let chat = model.conversations.chat(id: id), !chat.archived else { return nil }
        return chat
    }
    func archive(chat id: UUID) {
        if let chat = archivable(chat: id) { model.archiveChat(chat) }
    }

    /// A run's conversation: through its run when there is one, which marks the run seen.
    func openRun(chatID: UUID, runID: UUID?) {
        if let runID, let run = model.automations.run(id: runID) { model.openRunChat(run) }
        else { openChat(chatID) }
    }
    func openAutomation(_ id: UUID) { model.navigate(to: .automation(id)) }

    func readArchived(_ id: UUID) {
        if let chat = model.conversations.chat(id: id) { model.viewArchivedChat(chat) }
    }
    func unarchive(_ id: UUID) {
        if let chat = model.conversations.chat(id: id) { model.unarchiveChat(chat) }
    }

    /// The product's icon, drawn already, or nil while it is being read (the list draws the row
    /// again when it is ready).
    func icon(for productID: UUID) -> NSImage? {
        model.icons.image(for: model.products.product(id: productID)?.iconPath)
    }
    /// The icon picker, the SwiftUI one the sidebar always had, for the popover.
    func iconPicker(for productID: UUID) -> NSViewController? {
        guard let product = model.products.product(id: productID) else { return nil }
        return NSHostingController(rootView: ProductIconPicker(product: product).environment(model))
    }
}

/// Draws one row. Written apart from the list so how a row looks is in one place
/// (`SidebarCells.swift`); the list only says which row goes where.
@MainActor
protocol SidebarRowView: NSView {
    /// Shows the row; called for a new cell and for a reused one, so it sets everything.
    func show(_ row: SidebarRow, actions: SidebarActions)
    /// Not pointed at any more.
    func clearHover()
    /// Finds out anew whether the pointer is over it.
    func readHover()
}

/// What TestDrive's `sidebar` probe can do to a row: hover it, read its menu, click a part of it.
@MainActor
protocol SidebarDriven: NSView {
    var driveTitle: String { get }
    func driveHover(_ on: Bool)
    var driveHovering: Bool { get }
    func driveMenu() -> NSMenu?
    func driveClick(_ part: String)
}

@MainActor
enum SidebarCellKind: String, CaseIterable {
    case productsHeader, product, chat, more
    case agentHeader, agentChat, moreAgentChats
    case runsHeader, run, moreRuns, archivesHeader, archived

    init(_ kind: SidebarRow.Kind) {
        switch kind {
        case .productsHeader: self = .productsHeader
        case .product: self = .product
        case .chat: self = .chat
        case .more: self = .more
        case .agentHeader: self = .agentHeader
        case .agentChat: self = .agentChat
        case .moreAgentChats: self = .moreAgentChats
        case .runsHeader: self = .runsHeader
        case .run: self = .run
        case .moreRuns: self = .moreRuns
        case .archivesHeader: self = .archivesHeader
        case .archived: self = .archived
        }
    }

    var identifier: NSUserInterfaceItemIdentifier { NSUserInterfaceItemIdentifier("sidebar.\(rawValue)") }
}

/// The products and their chats, in an AppKit table that reuses its rows.
struct SidebarList: NSViewRepresentable {
    @Environment(AppModel.self) private var model
    @AppStorage("sidebar.products.collapsed") private var productsCollapsed = false

    func makeCoordinator() -> SidebarListCoordinator { SidebarListCoordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let coordinator = context.coordinator
        let table = SidebarTableView()
        table.headerView = nil
        table.backgroundColor = .clear
        table.intercellSpacing = NSSize(width: 0, height: SidebarMetrics.rowGap)
        table.selectionHighlightStyle = .none
        table.allowsEmptySelection = true
        table.focusRingType = .none
        table.style = .plain
        table.usesAutomaticRowHeights = false
        table.setAccessibilityLabel(String(localized: "Products"))
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("rows"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.dataSource = coordinator
        table.delegate = coordinator

        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.hasHorizontalScroller = false
        scroll.automaticallyAdjustsContentInsets = false
        scroll.contentInsets = NSEdgeInsets(top: 0, left: 0, bottom: 12, right: 0)

        coordinator.attach(table: table, model: model,
                           collapsed: { [productsCollapsed = $productsCollapsed] in productsCollapsed.wrappedValue },
                           setCollapsed: { [productsCollapsed = $productsCollapsed] in productsCollapsed.wrappedValue = $0 })
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        // The fold over all products lives in user defaults; SwiftUI tells us here when it moved.
        context.coordinator.productsCollapsedChanged(productsCollapsed)
    }

    static func dismantleNSView(_ scroll: NSScrollView, coordinator: SidebarListCoordinator) {
        coordinator.detach()
    }
}

/// The table's rows on the left of every gap between rows.
final class SidebarTableView: NSTableView {
    /// No row is "selected" in the table's sense — the selection is the model's route, drawn by the
    /// cells — so a click must not move a highlight of its own, and arrow keys stay the window's.
    override func validateProposedFirstResponder(_ responder: NSResponder, for event: NSEvent?) -> Bool { true }

    /// The list is moving: no row lights up. When it has stopped, the one under the pointer does.
    private(set) var scrolling = false
    private var scrolledTo: NSPoint?
    private var settle: DispatchWorkItem?
    static let settleAfter = 0.15

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        NotificationCenter.default.removeObserver(self, name: NSView.boundsDidChangeNotification, object: nil)
        guard let clip = superview as? NSClipView else { return }
        // The clip view's own movement, not the live-scroll notices: a mouse with a plain wheel
        // sends none of those.
        clip.postsBoundsChangedNotifications = true
        scrolledTo = clip.bounds.origin
        NotificationCenter.default.addObserver(self, selector: #selector(clipMoved(_:)),
                                               name: NSView.boundsDidChangeNotification, object: clip)
    }

    @objc private func clipMoved(_ note: Notification) {
        guard let clip = note.object as? NSClipView, clip.bounds.origin != scrolledTo else { return }
        scrolledTo = clip.bounds.origin
        if !scrolling {
            scrolling = true
            eachRow { $0.clearHover() }
        }
        settle?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.scrolling = false
            self.eachRow { $0.readHover() }
        }
        settle = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.settleAfter, execute: work)
    }

    private func eachRow(_ body: (SidebarRowView) -> Void) {
        enumerateAvailableRowViews { row, _ in
            if let cell = row.view(atColumn: 0) as? SidebarRowView { body(cell) }
        }
    }
}

@MainActor
final class SidebarListCoordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    private(set) var rows: [SidebarRow] = []
    private var folds = SidebarFolds()
    private weak var table: NSTableView?
    private var model: AppModel?
    private var collapsed: () -> Bool = { false }
    private var setCollapsed: (Bool) -> Void = { _ in }
    private var lastCollapsed: Bool?
    /// Bumped when the list goes away or starts over, so a change scheduled for an old one is dropped.
    private var generation = 0
    private var rebuildScheduled = false
    private var iconsAsked = Set<String>()
    /// Products whose icon has been looked for in their folders once (the SwiftUI group did it in
    /// its `.task`).
    private var adopted = Set<UUID>()

    /// How often the rows were built and how many cells were shown since the list began: read by the
    /// TestDrive probe that proves a streaming chat does not redraw the sidebar.
    static var counters = (builds: 0, cellsShown: 0, rowsChanged: 0)

    lazy var actions = SidebarActions(
        model: model!,
        fold: { [weak self] change in
            guard let self else { return }
            change(&self.folds)
            self.rebuild()
        },
        toggleProducts: { [weak self] in
            guard let self else { return }
            self.setCollapsed(!self.collapsed())
        })

    func attach(table: NSTableView, model: AppModel, collapsed: @escaping () -> Bool, setCollapsed: @escaping (Bool) -> Void) {
        self.table = table
        self.model = model
        self.collapsed = collapsed
        self.setCollapsed = setCollapsed
        lastCollapsed = collapsed()
        generation += 1
        rebuild()
    }

    func detach() {
        generation += 1
        table = nil
    }

    func productsCollapsedChanged(_ now: Bool) {
        guard now != lastCollapsed else { return }
        lastCollapsed = now
        rebuild()
    }

    /// Builds the rows while watching what they read, and applies the difference. Anything they read
    /// changing schedules one more build on the next turn of the run loop — after the model has
    /// finished the change it was making, so a burst of changes is one build.
    func rebuild() {
        guard let model, let table else { return }
        rebuildScheduled = false
        let generation = self.generation
        let folds = self.folds
        let collapsed = lastCollapsed ?? self.collapsed()
        let new = withObservationTracking {
            SidebarRows.build(model, folds: folds, productsCollapsed: collapsed)
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.scheduleRebuild(generation) }
        }
        Self.counters.builds += 1
        apply(new, to: table)
        for row in new {
            guard case .product(let line) = row.kind, !adopted.contains(line.id) else { continue }
            adopted.insert(line.id)
            Task { @MainActor in await model.adoptProductIconIfNeeded(line.id) }
        }
    }

    private func scheduleRebuild(_ generation: Int) {
        guard generation == self.generation, !rebuildScheduled else { return }
        rebuildScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self, generation == self.generation, self.rebuildScheduled else { return }
            self.rebuild()
        }
    }

    private func apply(_ new: [SidebarRow], to table: NSTableView) {
        let old = rows
        guard old != new else { return }
        let diff = SidebarDiff.between(old, new)
        let structural = !diff.removed.isEmpty || !diff.inserted.isEmpty || !diff.moved.isEmpty
        if !structural {
            rows = new
            refresh(diff.changed, in: table)
            return
        }
        // A whole first fill, or a change too large to animate row by row: one reload.
        if old.isEmpty || diff.removed.count + diff.inserted.count + diff.moved.count > 60 {
            rows = new
            table.reloadData()
            return
        }
        table.beginUpdates()
        // Removals against the old indexes, then moves and insertions against the new: the order
        // NSTableView reads a batch in. Moves are replayed on a shadow of the order so each one
        // names where its row is at that moment.
        table.removeRows(at: diff.removed, withAnimation: .effectFade)
        var shadow = old.enumerated().filter { !diff.removed.contains($0.offset) }.map(\.element.id)
        let target = new.map(\.id)
        for (to, id) in target.enumerated() {
            if let from = shadow.firstIndex(of: id) {
                if from != to {
                    table.moveRow(at: from, to: to)
                    shadow.insert(shadow.remove(at: from), at: to)
                }
            } else {
                table.insertRows(at: IndexSet(integer: to), withAnimation: .effectFade)
                shadow.insert(id, at: to)
            }
        }
        rows = new
        table.endUpdates()
        refresh(diff.changed, in: table)
        // A row that ends a group now, or no longer does, keeps its height right.
        table.noteHeightOfRows(withIndexesChanged: IndexSet(integersIn: 0..<new.count))
    }

    /// Shows the new contents in the kept rows that changed, in the cells already on screen.
    private func refresh(_ changed: IndexSet, in table: NSTableView) {
        guard !changed.isEmpty else { return }
        Self.counters.rowsChanged += changed.count
        var heights = IndexSet()
        for i in changed where i < rows.count {
            if let view = table.view(atColumn: 0, row: i, makeIfNecessary: false) as? SidebarRowView {
                view.show(rows[i], actions: actions)
                Self.counters.cellsShown += 1
            }
            // An icon found for a product already on screen (adopted from its folders, or picked)
            // is read here too, not only when its cell is made.
            prepareIconIfNeeded(rows[i])
            heights.insert(i)
        }
        table.noteHeightOfRows(withIndexesChanged: heights)
    }

    // MARK: Table

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        guard row < rows.count else { return 0 }
        return SidebarMetrics.height(of: rows[row])
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row < rows.count else { return nil }
        let item = rows[row]
        let kind = SidebarCellKind(item.kind)
        let view = (tableView.makeView(withIdentifier: kind.identifier, owner: nil) as? SidebarRowView)
            ?? SidebarCells.make(kind)
        view.identifier = kind.identifier
        view.show(item, actions: actions)
        Self.counters.cellsShown += 1
        prepareIconIfNeeded(item)
        return view
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { false }

    private func prepareIconIfNeeded(_ row: SidebarRow) {
        guard case .product(let line) = row.kind, !line.iconKey.isEmpty, actions.icon(for: line.id) == nil else { return }
        prepareIcon(line.iconKey)
    }

    /// Reads an icon off the main thread once, then draws the product rows that use it again.
    private func prepareIcon(_ path: String) {
        guard let model, !iconsAsked.contains(path) else { return }
        iconsAsked.insert(path)
        let generation = self.generation
        Task { @MainActor [weak self] in
            await model.icons.prepare(path)
            guard let self, generation == self.generation, let table = self.table else { return }
            let again = IndexSet(self.rows.indices.filter {
                if case .product(let line) = self.rows[$0].kind { return line.iconKey == path }
                return false
            })
            self.refresh(again, in: table)
        }
    }
}
