import XCTest
import AppKit
@testable import Bulava

/// The AppKit sidebar is fed plain rows and redraws only those that changed. These hold the rows to
/// what the SwiftUI groups showed, and the difference to what really changed: a streaming answer
/// changes no row, a renamed chat changes one, a product that rose to the top moves as a block.
nonisolated final class SidebarRowsTests: XCTestCase {
    private var scratch: URL!

    override func setUp() {
        super.setUp()
        scratch = FileManager.default.temporaryDirectory.appendingPathComponent("sidebar-rows-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        setenv("BULAVA_STATE_DIR", scratch.appendingPathComponent("state").path, 1)
    }

    override func tearDown() {
        unsetenv("BULAVA_STATE_DIR")
        try? FileManager.default.removeItem(at: scratch)
        super.tearDown()
    }

    @MainActor private func chats(_ rows: [SidebarRow]) -> [ChatLine] {
        rows.compactMap { if case .chat(let line) = $0.kind { return line }; return nil }
    }

    @MainActor private func agentChats(_ rows: [SidebarRow]) -> [ChatLine] {
        rows.compactMap { if case .agentChat(let line) = $0.kind { return line }; return nil }
    }

    @MainActor
    func testAgentChatsHaveTheirOwnFoldAndProductMark() throws {
        let m = AppModel()
        let product = m.products.add(name: "Alpha")
        let pid = product.id
        let mine = m.conversations.currentChat(for: pid)
        m.conversations.appendUser("Моя розмова", productID: pid, chatID: mine.id)
        m.navigate(to: .product(pid))
        var folds = SidebarFolds()
        func rows() -> [SidebarRow] {
            SidebarRows.group(m, product: product, here: true, folds: folds)
        }
        XCTAssertFalse(rows().contains { if case .agentHeader = $0.kind { return true }; return false })

        let agent = m.conversations.adoptChat(id: UUID(), for: pid, byAgent: true)
        m.conversations.appendUser("Перевірити звіт", productID: pid, chatID: agent.id)
        // An assistant continuing an existing conversation leaves its original owner intact.
        _ = m.conversations.adoptChat(id: mine.id, for: pid, byAgent: true)
        XCTAssertEqual(m.conversations.chats(for: pid).map(\.id), [mine.id])
        XCTAssertEqual(chats(rows()).map(\.id), [mine.id])
        XCTAssertTrue(agentChats(rows()).isEmpty)
        XCTAssertEqual(rows().last?.kind, .agentHeader(
            productID: pid, count: 1, waiting: false, unfolded: false, forced: false))

        m.sendingChatIDs.insert(agent.id)
        guard case .product(let working) = rows().first?.kind else { return XCTFail() }
        XCTAssertEqual(working.mark, .working)
        folds.agentOpen.insert(pid)
        let line = try XCTUnwrap(agentChats(rows()).first)
        XCTAssertEqual(line.id, agent.id)
        XCTAssertEqual(line.mark, .working)
        XCTAssertFalse(line.selected)
        XCTAssertFalse(line.pinned)
        XCTAssertEqual(rows().last?.id, "g:\(agent.id)")

        m.sendingChatIDs.remove(agent.id)
        m.chatErrors[agent.id] = "boom"
        XCTAssertEqual(agentChats(rows()).first?.mark, .failed)
        folds.agentOpen.remove(pid)
        guard case .product(let failed) = rows().first?.kind else { return XCTFail() }
        XCTAssertEqual(failed.mark, .failed)
        XCTAssertEqual(rows().last?.kind, .agentHeader(
            productID: pid, count: 1, waiting: true, unfolded: false, forced: false))
        XCTAssertTrue(rows().last?.endsGroup == true)
    }

    /// Somebody who connected no assistant never meets its group, whatever else the product holds.
    /// It comes with the first chat an assistant starts there, and goes with the last.
    @MainActor
    func testWithoutAnAssistantThereIsNoSignOfItsChats() throws {
        let m = AppModel()
        let plain = m.products.add(name: "Alpha"), helped = m.products.add(name: "Beta")
        for product in [plain, helped] {
            let first = m.conversations.currentChat(for: product.id)
            m.conversations.appendUser("Моя розмова", productID: product.id, chatID: first.id)
            // A chat begun on the phone comes through the same link and is still his own.
            let phone = m.conversations.adoptChat(id: UUID(), for: product.id)
            m.conversations.appendUser("З телефона", productID: product.id, chatID: phone.id)
        }
        var folds = SidebarFolds()
        folds.agentOpen = [plain.id, helped.id]
        folds.allAgentChats = [plain.id, helped.id]
        func agentRows(_ product: Product) -> Int {
            SidebarRows.group(m, product: product, here: true, folds: folds).filter {
                switch $0.kind {
                case .agentHeader, .agentChat, .moreAgentChats: true
                default: false
                }
            }.count
        }
        XCTAssertEqual(agentRows(plain), 0)
        XCTAssertEqual(agentRows(helped), 0)
        XCTAssertEqual(m.conversations.chats(for: plain.id).count, 2)

        let agent = m.conversations.adoptChat(id: UUID(), for: helped.id, byAgent: true)
        m.conversations.appendUser("Перевірити звіт", productID: helped.id, chatID: agent.id)
        XCTAssertEqual(agentRows(helped), 2)
        XCTAssertEqual(agentRows(plain), 0)
        m.conversations.setArchived(agent.id, true)
        XCTAssertEqual(agentRows(helped), 0)
    }

    @MainActor
    func testSelectedAgentChatHoldsFoldOpenAmongEightThenAll() throws {
        let m = AppModel()
        let product = m.products.add(name: "Alpha")
        let pid = product.id
        let mine = m.conversations.currentChat(for: pid)
        for i in 0..<(SidebarRows.runsVisible + 3) {
            let chat = m.conversations.adoptChat(id: UUID(), for: pid, byAgent: true)
            m.conversations.appendUser("Звіт \(i)", productID: pid, chatID: chat.id)
        }
        let ordered = m.conversations.agentChats(for: pid)
        let oldest = try XCTUnwrap(ordered.last)
        m.conversations.open(oldest.id, for: pid)
        var folds = SidebarFolds()
        let held = SidebarRows.group(m, product: product, here: true, folds: folds)
        XCTAssertTrue(held.contains { $0.kind == .agentHeader(
            productID: pid, count: ordered.count, waiting: false, unfolded: true, forced: true) })
        XCTAssertEqual(agentChats(held).count, SidebarRows.runsVisible)
        XCTAssertEqual(agentChats(held).last?.id, oldest.id)
        XCTAssertEqual(agentChats(held).filter(\.selected).map(\.id), [oldest.id])
        XCTAssertFalse(chats(held).contains(where: \.selected))
        XCTAssertEqual(held.last?.kind, .moreAgentChats(productID: pid, all: false))

        folds.allAgentChats.insert(pid)
        let all = SidebarRows.group(m, product: product, here: true, folds: folds)
        XCTAssertEqual(agentChats(all).map(\.id), ordered.map(\.id))
        XCTAssertEqual(all.last?.kind, .moreAgentChats(productID: pid, all: true))
        XCTAssertEqual(Set(all.map(\.id)).count, all.count)
        m.conversations.open(mine.id, for: pid)
        let closed = SidebarRows.group(m, product: product, here: true, folds: folds)
        XCTAssertTrue(agentChats(closed).isEmpty)
        XCTAssertEqual(chats(closed).filter(\.selected).map(\.id), [mine.id])
    }

    @MainActor
    func testRowsAreTheGroupsAsTheyWereShown() throws {
        let m = AppModel()
        let product = m.products.add(name: "Alpha")
        var ids: [UUID] = []
        for i in 0..<7 {
            let chat = i == 0 ? m.conversations.currentChat(for: product.id) : m.conversations.newChat(for: product.id)
            m.conversations.appendUser("Робота \(i)", productID: product.id, chatID: chat.id)
            ids.append(chat.id)
            Thread.sleep(forTimeInterval: 0.005)
        }
        m.navigate(to: .product(product.id))

        let rows = SidebarRows.build(m, folds: SidebarFolds(), productsCollapsed: false)
        XCTAssertEqual(rows.first?.id, "products", "the Products header comes first")
        XCTAssertEqual(chats(rows).count, SidebarRows.visible, "five chats before Show more")
        let more = try XCTUnwrap(rows.first { if case .more = $0.kind { return true }; return false })
        guard case .more(_, let expanded, let folded) = more.kind else { return XCTFail() }
        XCTAssertFalse(expanded)
        XCTAssertEqual(folded, 2)
        XCTAssertTrue(rows.last?.endsGroup == true, "the group's last row leaves the gap under it")
        XCTAssertEqual(chats(rows).filter(\.selected).count, 1, "one chat marked: the one on screen")

        var folds = SidebarFolds()
        folds.expanded.insert(product.id)
        XCTAssertEqual(chats(SidebarRows.build(m, folds: folds, productsCollapsed: false)).count, 7, "Show more shows them all")
        XCTAssertEqual(SidebarRows.build(m, folds: folds, productsCollapsed: true).map(\.id), ["products"],
                       "folded Products leaves only its header")
    }

    @MainActor
    func testAStreamingAnswerChangesNoRow() throws {
        let m = AppModel()
        let product = m.products.add(name: "Alpha")
        let chat = m.conversations.currentChat(for: product.id)
        m.conversations.appendUser("Зроби звіт", productID: product.id, chatID: chat.id)
        let answer = ConversationEntry(productID: product.id, chatID: chat.id, kind: .foreman, text: "Почав")
        m.conversations.append(answer)
        m.navigate(to: .product(product.id))
        let before = SidebarRows.build(m, folds: SidebarFolds(), productsCollapsed: false)

        for n in 1...20 {
            m.conversations.updateBlocks(entryID: answer.id, blocks: [], text: String(repeating: "слово ", count: n * 10), persist: false)
        }
        let after = SidebarRows.build(m, folds: SidebarFolds(), productsCollapsed: false)
        XCTAssertTrue(SidebarDiff.between(before, after).isEmpty, "twenty chunks of an answer redraw nothing in the sidebar")

        m.conversations.rename(chat.id, to: "Звіт за грудень")
        let renamed = SidebarRows.build(m, folds: SidebarFolds(), productsCollapsed: false)
        let diff = SidebarDiff.between(after, renamed)
        XCTAssertEqual(diff.changed, IndexSet(integer: renamed.firstIndex { $0.id == "c:\(chat.id)" }!),
                       "a renamed chat is the one row that changes")
        XCTAssertTrue(diff.inserted.isEmpty && diff.removed.isEmpty && diff.moved.isEmpty)
    }

    @MainActor
    func testAProductThatRoseMovesAsABlock() {
        func row(_ id: String) -> SidebarRow { SidebarRow(id: id, kind: .productsHeader(collapsed: false)) }
        let old = ["products", "p:a", "c:a1", "c:a2", "p:b", "c:b1"].map(row)
        let new = ["products", "p:b", "c:b1", "p:a", "c:a1", "c:a2"].map(row)
        let diff = SidebarDiff.between(old, new)
        XCTAssertTrue(diff.inserted.isEmpty && diff.removed.isEmpty && diff.changed.isEmpty)
        XCTAssertEqual(diff.moved.count, 2, "only B's two rows move; A's stay where they are relative to each other")

        // Replayed as NSTableView reads a batch, the moves give the new order.
        var shadow = old.map(\.id)
        for (to, id) in new.map(\.id).enumerated() {
            if let from = shadow.firstIndex(of: id), from != to { shadow.insert(shadow.remove(at: from), at: to) }
        }
        XCTAssertEqual(shadow, new.map(\.id))
    }

    @MainActor
    func testInsertionsAndRemovalsAreFoundByID() {
        func row(_ id: String) -> SidebarRow { SidebarRow(id: id, kind: .productsHeader(collapsed: false)) }
        let old = ["products", "p:a", "c:a1", "c:a2", "m:a"].map(row)
        let new = ["products", "p:a", "c:a0", "c:a1", "m:a"].map(row)
        let diff = SidebarDiff.between(old, new)
        XCTAssertEqual(diff.removed, IndexSet(integer: 3))
        XCTAssertEqual(diff.inserted, IndexSet(integer: 2))
        XCTAssertTrue(diff.moved.isEmpty)
    }

    /// The list itself: rows in an NSTableView that reuses its cells, and a change to one chat
    /// redraws only its row.
    @MainActor
    func testTheTableRedrawsOnlyTheRowThatChanged() async throws {
        let m = AppModel()
        let product = m.products.add(name: "Alpha")
        let chat = m.conversations.currentChat(for: product.id)
        m.conversations.appendUser("Перша", productID: product.id, chatID: chat.id)
        let other = m.conversations.newChat(for: product.id)
        m.conversations.appendUser("Друга", productID: product.id, chatID: other.id)
        m.navigate(to: .product(product.id))

        let table = SidebarTableView(frame: NSRect(x: 0, y: 0, width: 260, height: 600))
        table.addTableColumn(NSTableColumn(identifier: NSUserInterfaceItemIdentifier("rows")))
        let coordinator = SidebarListCoordinator()
        table.dataSource = coordinator
        table.delegate = coordinator
        var collapsed = false
        coordinator.attach(table: table, model: m, collapsed: { collapsed }, setCollapsed: { collapsed = $0 })
        XCTAssertEqual(table.numberOfRows, coordinator.rows.count)
        XCTAssertGreaterThanOrEqual(coordinator.rows.count, 4, "header, product, two chats")

        let before = SidebarListCoordinator.counters
        m.conversations.rename(other.id, to: "Інша назва")
        try await Task.sleep(for: .milliseconds(300))
        let after = SidebarListCoordinator.counters
        print("sidebar builds for one rename: \(after.builds - before.builds)")
        XCTAssertLessThanOrEqual(after.builds - before.builds, 2, "a change is built once (the store may finish it in a second step)")
        XCTAssertEqual(after.rowsChanged - before.rowsChanged, 1, "one row redrawn")
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(SidebarListCoordinator.counters.builds, after.builds, "and then the list is still: no build feeds another")
        guard case .chat(let line) = coordinator.rows.first(where: { $0.id == "c:\(other.id)" })?.kind else { return XCTFail() }
        XCTAssertEqual(line.title, "Інша назва")
    }

    /// Rows scrolled from under a still pointer do not stay lit: none is while the list moves, and
    /// once it has stopped only the row under the pointer is.
    @MainActor
    func testScrollingLeavesNoRowLit() async throws {
        let m = AppModel()
        for p in 0..<12 {
            let product = m.products.add(name: "Product \(p)")
            for c in 0..<4 {
                let chat = m.conversations.newChat(for: product.id)
                m.conversations.appendUser("Чат \(p)-\(c)", productID: product.id, chatID: chat.id)
            }
        }
        let table = SidebarTableView(frame: NSRect(x: 0, y: 0, width: 260, height: 400))
        table.headerView = nil
        table.addTableColumn(NSTableColumn(identifier: NSUserInterfaceItemIdentifier("rows")))
        let coordinator = SidebarListCoordinator()
        table.dataSource = coordinator
        table.delegate = coordinator
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 260, height: 400))
        scroll.documentView = table
        // Under the pointer wherever it is, unseen, and out of the way of a click.
        let pointer = NSEvent.mouseLocation
        let window = NSWindow(contentRect: NSRect(x: pointer.x - 130, y: pointer.y - 200, width: 260, height: 400),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.contentView = scroll
        window.orderFront(nil)
        defer { window.close() }
        coordinator.attach(table: table, model: m, collapsed: { false }, setCollapsed: { _ in })
        window.layoutIfNeeded()

        func cells() -> [NSView & SidebarDriven] {
            var found: [NSView & SidebarDriven] = []
            table.enumerateAvailableRowViews { row, _ in
                if let cell = row.view(atColumn: 0) as? NSView & SidebarDriven { found.append(cell) }
            }
            return found
        }
        func lit() -> [String] { cells().filter(\.driveHovering).map(\.driveTitle) }
        cells().prefix(6).forEach { $0.driveHover(true) }
        XCTAssertGreaterThanOrEqual(lit().count, 5, "the rows left lit, as he saw them")

        for step in 1...8 {
            scroll.contentView.scroll(to: NSPoint(x: 0, y: CGFloat(step) * 12))
            scroll.reflectScrolledClipView(scroll.contentView)
            window.layoutIfNeeded()
            cells().last?.driveHover(true)
            XCTAssertEqual(lit(), [], "a row lit while the list moves")
            try await Task.sleep(for: .milliseconds(16))
        }
        try await Task.sleep(for: .seconds(SidebarTableView.settleAfter + 0.2))
        window.layoutIfNeeded()
        let at = window.mouseLocationOutsideOfEventStream
        let under = cells().filter { $0.driveHovering && !$0.convert($0.bounds, to: nil).contains(at) }
        XCTAssertTrue(under.isEmpty, "a row lit away from the pointer")
        XCTAssertLessThanOrEqual(lit().count, 1)
        XCTAssertFalse(table.scrolling)
        // The list answers the pointer again.
        cells().first?.driveHover(true)
        XCTAssertTrue(cells().first?.driveHovering == true)
    }

    /// A chat's state changing — working, then failed — changes its row alone, and the mark is the
    /// one the row shows.
    @MainActor
    func testAStateChangeRedrawsOnlyThatChatsRow() throws {
        let m = AppModel()
        let product = m.products.add(name: "Alpha")
        let chat = m.conversations.currentChat(for: product.id)
        m.conversations.appendUser("Перша", productID: product.id, chatID: chat.id)
        let other = m.conversations.newChat(for: product.id)
        m.conversations.appendUser("Друга", productID: product.id, chatID: other.id)
        m.navigate(to: .product(product.id))
        let rows0 = SidebarRows.build(m, folds: SidebarFolds(), productsCollapsed: false)

        m.sendingChatIDs.insert(chat.id)
        let rows1 = SidebarRows.build(m, folds: SidebarFolds(), productsCollapsed: false)
        let i = try XCTUnwrap(rows1.firstIndex { $0.id == "c:\(chat.id)" })
        XCTAssertEqual(SidebarDiff.between(rows0, rows1).changed, IndexSet(integer: i), "working: its row alone")
        guard case .chat(let working) = rows1[i].kind else { return XCTFail() }
        XCTAssertEqual(working.mark, .working)

        m.sendingChatIDs.remove(chat.id)
        m.chatErrors[chat.id] = "boom"
        let rows2 = SidebarRows.build(m, folds: SidebarFolds(), productsCollapsed: false)
        XCTAssertEqual(SidebarDiff.between(rows1, rows2).changed, IndexSet(integer: i), "failed: its row alone")
        guard case .chat(let failed) = rows2[i].kind else { return XCTFail() }
        XCTAssertEqual(failed.mark, .failed)
    }

    /// More than eight runs: the fold shows eight and "Show all N runs"; the one on screen is among
    /// the eight even when it is the oldest; "Show all" shows them all.
    @MainActor
    func testTheRunsFoldShowsEightThenAll() throws {
        let m = AppModel()
        let product = m.products.add(name: "Alpha")
        _ = m.conversations.currentChat(for: product.id)
        let a = Automation(productID: product.id, projectID: UUID(), name: "Щогодинна перевірка", brief: "x", trigger: .manual)
        m.automations.add(a)
        var chats: [UUID] = []
        for i in 0..<11 {
            let runID = UUID()
            let chat = m.conversations.newAutomationChat(id: UUID(), for: product.id, runID: runID, copyID: nil,
                                                         title: "Перевірка \(i)")
            var run = AutomationRun(id: runID, automationID: a.id, occurrence: "o\(i)", reason: .manual,
                                    state: .finished, briefRevision: 1)
            run.chatID = chat.id
            run.result = .done
            _ = m.automations.record(run)
            chats.append(chat.id)
            Thread.sleep(forTimeInterval: 0.005)
        }
        func runs(_ rows: [SidebarRow]) -> [RunLine] {
            rows.compactMap { if case .run(let line) = $0.kind { return line }; return nil }
        }
        var folds = SidebarFolds()
        XCTAssertTrue(runs(SidebarRows.build(m, folds: folds, productsCollapsed: false)).isEmpty, "folded at first")

        folds.runsOpen.insert(product.id)
        let open = SidebarRows.build(m, folds: folds, productsCollapsed: false)
        XCTAssertEqual(runs(open).count, SidebarRows.runsVisible)
        let more = try XCTUnwrap(open.first { if case .moreRuns = $0.kind { return true }; return false })
        guard case .moreRuns(_, let all, let total) = more.kind else { return XCTFail() }
        XCTAssertFalse(all)
        XCTAssertEqual(total, 11)

        let oldest = try XCTUnwrap(chats.first)
        m.conversations.open(oldest, for: product.id)
        m.navigate(to: .product(product.id))
        let held = runs(SidebarRows.build(m, folds: folds, productsCollapsed: false))
        XCTAssertEqual(held.count, SidebarRows.runsVisible)
        XCTAssertEqual(held.last?.chatID, oldest, "the run on screen is kept among the eight")
        XCTAssertTrue(held.last?.selected == true)

        folds.allRuns.insert(product.id)
        XCTAssertEqual(runs(SidebarRows.build(m, folds: folds, productsCollapsed: false)).count, 11, "Show all shows all")
    }

    /// An icon given to a product whose row is already shown is read and drawn without the row
    /// being made again (the list asks for it when it refreshes the row, not only when it makes it).
    @MainActor
    func testAnIconGivenToAShownProductIsRead() async throws {
        let m = AppModel()
        let product = m.products.add(name: "Alpha")
        m.navigate(to: .product(product.id))
        let table = SidebarTableView(frame: NSRect(x: 0, y: 0, width: 260, height: 600))
        table.addTableColumn(NSTableColumn(identifier: NSUserInterfaceItemIdentifier("rows")))
        let coordinator = SidebarListCoordinator()
        table.dataSource = coordinator
        table.delegate = coordinator
        var collapsed = false
        coordinator.attach(table: table, model: m, collapsed: { collapsed }, setCollapsed: { collapsed = $0 })

        let icon = scratch.appendingPathComponent("icon.png")
        let picture = NSImage(size: NSSize(width: 64, height: 64), flipped: false) { rect in
            NSColor.systemOrange.setFill(); rect.fill(); return true
        }
        let rep = try XCTUnwrap(NSBitmapImageRep(data: try XCTUnwrap(picture.tiffRepresentation)))
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: icon)
        XCTAssertNil(m.icons.image(for: icon.path))

        m.products.setIcon(icon.path, for: product.id)
        for _ in 0..<40 where m.icons.image(for: icon.path) == nil { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertNotNil(m.icons.image(for: icon.path), "the shown row's new icon was read")
    }
}
