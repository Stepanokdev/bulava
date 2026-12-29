import os
import Foundation
import AppKit

/// Checks that run inside the live app, on its real window — for the things a unit test cannot
/// show: whether one answer selects and copies as a whole, whether the field grows after a long
/// dictation or a narrower window, whether a long thread keeps up while an answer streams in, and
/// whether a long recording is transcribed without the window standing still.
///
/// Reached only through `TestDrive`, so only when `BULAVA_TEST_INBOX` is set. Each probe answers
/// in the reply file with what it measured; the frames are taken from outside, of this window.
///
///     {"do":"probe","probe":"selectcopy"}
///     {"do":"probe","probe":"draft","product":"Night","text":"…"}
///     {"do":"probe","probe":"width","width":900}
///     {"do":"probe","probe":"stream","product":"Night","seconds":8}
///     {"do":"probe","probe":"scrolltop"}
///     {"do":"probe","probe":"find","text":"Whisper"}
///     {"do":"probe","probe":"transcribe","path":"/tmp/three-minutes.m4a","language":"uk"}
///     {"do":"probe","probe":"blankwatch","seconds":12}
///     {"do":"probe","probe":"order","to":"back"}
///     {"do":"probe","probe":"perf","action":"chat","title":"…","seconds":4}  — how long the window
///       stood still while that chat opened (or "action":"wheel","lines":-40 while it scrolled)
///     {"do":"probe","probe":"press","label":"Пайплайн","exact":true}      — a click on what says that
///     {"do":"probe","probe":"enter","label":"Message Night Shift…","text":"…"} — typing into that field
extension TestDrive {

    func probe(_ obj: [String: Any], _ model: AppModel) {
        let which = (obj["probe"] as? String) ?? ""
        switch which {
        case "selectcopy": selectAndCopy()
        case "draft":      dictateIntoField(obj, model)
        case "width":      resizeWindow(obj, model)
        case "stream":     streamAnswer(obj, model)
        case "feed":       feedAnswer(obj, model)
        case "memory":     note("memory: " + Self.footprintAfterRelief())
        case "scrolltop":  scrollThreadToTop()
        case "find":       findInThread(obj, model)
        case "transcribe": transcribe(obj)
        case "thread":     note("thread: " + threadState())
        case "chat":       openChat(obj, model)
        case "click":      pointer(obj, drag: false)
        case "press":      press(obj)
        case "type":
            // What typing would do now: the text goes to the window's first responder, whichever
            // field that is — without making this window key, which would take his keyboard away.
            let text = (obj["text"] as? String) ?? ""
            if let field = window?.firstResponder as? NSTextView {
                field.insertText(text, replacementRange: field.selectedRange())
                note("type: \(text.count) characters into \(type(of: field))")
            } else {
                note("type: nothing takes the keyboard (\(window?.firstResponder.map { "\(type(of: $0))" } ?? "none"))")
            }
        case "escape", "return":
            // Esc or Return as the field with the keyboard reads it: its key bindings turn the key
            // into cancelOperation: or insertNewline:, without making this window key.
            let isReturn = (obj["probe"] as? String) == "return"
            guard let window, let field = window.firstResponder as? NSTextView,
                  let esc = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                             timestamp: ProcessInfo.processInfo.systemUptime,
                                             windowNumber: window.windowNumber, context: nil,
                                             characters: isReturn ? "\r" : "\u{1b}",
                                             charactersIgnoringModifiers: isReturn ? "\r" : "\u{1b}",
                                             isARepeat: false, keyCode: isReturn ? 36 : 53) else {
                note("\(isReturn ? "return" : "escape"): nothing takes the keyboard"); return
            }
            field.interpretKeyEvents([esc])
            note("\(isReturn ? "return" : "escape"): into \(type(of: field))")
        case "enter":      enter(obj)
        case "drag":       pointer(obj, drag: true)
        case "key":        key(obj)
        case "menuitem":   menuItem(obj, model)
        case "toptext":    note("toptext: " + topText())
        case "newchat":
            // A new, empty chat in the product, as "New chat" opens one: {"do":"probe","probe":"newchat","product":"…"}
            guard let product = productNamed(obj["product"] as? String, model) else { return }
            model.newChat(in: product.id)
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(800))
                let chat = model.conversations.displayedChatID(for: product.id)
                self?.note("newchat: \(chat?.uuidString ?? "-"), \(chat.map { model.visibleEntries(inChat: $0).count } ?? -1) messages")
            }
        case "usermessage":
            // His own message landing in the open chat, as the composer's send puts it there —
            // without sending anything anywhere: {"do":"probe","probe":"usermessage","product":"…"}
            guard let product = productNamed(obj["product"] as? String, model) else { return }
            let chat = model.conversations.currentChat(for: product.id)
            _ = model.conversations.appendUser("Перевірка: моє повідомлення внизу", productID: product.id, chatID: chat.id)
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(1500))
                self?.note("usermessage: " + (self?.threadState() ?? ""))
            }
        case "attachments":
            // What the open chat's draft holds: {"do":"probe","probe":"attachments","product":"…"}.
            // "incoming":"name" adds a file that never arrives, to see it waited for; "clear" empties.
            guard let product = productNamed(obj["product"] as? String, model) else { return }
            let slot = model.draftSlot(for: product.id)
            if obj["clear"] as? Bool == true {
                model.composerAttachments[slot] = nil
                model.composerIncoming[slot] = nil
                model.setDraftText("", slot: slot)
            }
            if let name = obj["incoming"] as? String {
                model.composerIncoming[slot, default: []].append(IncomingAttachment(name: name.isEmpty ? nil : name))
            }
            if obj["activate"] as? Bool == true {
                NSApp.activate(ignoringOtherApps: true)
                window?.makeKeyAndOrderFront(nil)
            }
            if obj["focus"] as? Bool == true { window?.makeFirstResponder(composerText) }
            note("attachments: \(model.draftAttachments(slot: slot).map(\.filename)) "
                 + "incoming \(model.incomingAttachments(slot: slot).count) text “\(model.draftText(slot: slot))” "
                 + "field \(composerText.flatMap { $0.window?.convertToScreen($0.convert($0.visibleRect, to: nil)) }.map { "\($0)" } ?? "none") "
                 + "window \(window?.frame ?? .zero) active \(NSApp.isActive) key \(window?.isKeyWindow == true) "
                 + "typing \(composerText.map { $0.window?.firstResponder === $0 } ?? false)")
        case "blur":       window?.makeFirstResponder(nil); note("blur: no field has the keyboard")
        case "send":
            // What a menu item does once chosen: its action, down the responder chain.
            let action = (obj["action"] as? String) ?? ""
            let handled = NSApp.sendAction(Selector(action), to: nil, from: nil)
            note("send \(action): handled=\(handled)")
        case "undo":
            let u = window?.undoManager
            // {"probe":"undo","perform":"undo"|"redo"} — what Edit → Undo does in a key window.
            switch obj["perform"] as? String {
            case "undo": u?.undo()
            case "redo": u?.redo()
            default: break
            }
            note("undo: manager=\(u.map { "\(ObjectIdentifier($0))" } ?? "none") canUndo=\(u?.canUndo ?? false) "
                 + "canRedo=\(u?.canRedo ?? false) action=\(u?.undoActionName ?? "") responder=\(window?.firstResponder.map { "\(type(of: $0))" } ?? "none")")
        case "run":        Task { @MainActor [weak self] in self?.note("run: " + (await self?.runState(model) ?? "")) }
        case "wheel":      wheel(obj)
        case "blankwatch": watchForBlankThread(obj)
        case "perf":       measure(obj, model)
        case "sidebar":    driveSidebar(obj, model)
        case "where":
            // A window in front gets a frame within 16 ms of a change, and SwiftUI hands its AppKit
            // views their new state in that frame. The Bulava under test runs behind his windows at
            // background priority, where that frame can wait seconds: the views read then still
            // showed the screen before the click. So the frame is asked for — layout and drawing,
            // as a window in front has them — and the state is read after it, on the next turn.
            window?.contentView?.layoutSubtreeIfNeeded()
            window?.displayIfNeeded()
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(120))
                guard let self else { return }
                self.window?.contentView?.layoutSubtreeIfNeeded()
                self.window?.displayIfNeeded()
                self.note(self.whereNow(model))
            }
        case "layers":
            // {"do":"probe","probe":"layers","x":0.8,"y":0.4} — every view under a point of the
            // window (fractions of its content), deepest last, with what it paints: what draws a
            // surface nobody's SwiftUI code names.
            guard let content = window?.contentView else { note("layers: no window"); return }
            let point = NSPoint(x: content.bounds.width * ((obj["x"] as? Double) ?? 0.5),
                                y: content.bounds.height * (1 - ((obj["y"] as? Double) ?? 0.5)))
            var lines: [String] = []
            func walk(_ view: NSView, _ depth: Int) {
                let p = view.convert(point, from: content)
                guard !view.isHidden, view.bounds.contains(p) else { return }
                var paint = ""
                if let fx = view as? NSVisualEffectView { paint += " material \(fx.material.rawValue) blending \(fx.blendingMode.rawValue)" }
                if let scroll = view as? NSScrollView { paint += " drawsBackground \(scroll.drawsBackground) \(scroll.backgroundColor)" }
                if let clip = view as? NSClipView { paint += " drawsBackground \(clip.drawsBackground)" }
                if let bg = view.layer?.backgroundColor { paint += " layer \(bg)" }
                if let filters = view.layer?.filters, !filters.isEmpty { paint += " filters \(filters)" }
                lines.append(String(repeating: " ", count: depth) + "\(type(of: view)) \(Int(view.frame.width))×\(Int(view.frame.height))" + paint)
                for sub in view.subviews { walk(sub, depth + 1) }
            }
            walk(content.superview ?? content, 0)
            note("layers:\n" + lines.joined(separator: "\n"))
        case "farphrase":
            // A phrase said once in the open chat, in one of its earliest answers — far above what
            // the thread shows when it opens, for Find to reach.
            guard let product = model.selectedProductID,
                  let chat = model.conversations.displayedChatID(for: product) else { note("farphrase: no chat"); return }
            let entries = model.visibleEntries(inChat: chat)
            let all = entries.map { $0.text.lowercased() }
            var found: (String, Int)?
            search: for (i, entry) in entries.enumerated().prefix(40) where entry.kind != .user {
                let words = entry.text.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
                guard words.count >= 6 else { continue }
                for start in stride(from: 0, to: words.count - 3, by: 2) {
                    let phrase = words[start..<start + 3].joined(separator: " ")
                    guard phrase.count >= 14, entry.text.contains(phrase) else { continue }
                    let lower = phrase.lowercased()
                    if all.filter({ $0.contains(lower) }).count == 1 { found = (phrase, i); break search }
                }
            }
            // And a word the chat's answers say in a few places, for walking between results.
            var common: String?
            var counts: [String: Int] = [:]
            for entry in entries where entry.kind != .user {
                let words = Set(entry.text.split(whereSeparator: { !$0.isLetter }).map { $0.lowercased() }
                    .filter { $0.count >= 8 })
                for word in words { counts[word, default: 0] += 1 }
            }
            common = counts.filter { (4...12).contains($0.value) }.max { a, b in
                a.value == b.value ? a.key > b.key : a.value < b.value }?.key
            if let (phrase, i) = found {
                note("farphrase: \(phrase)|entry \(i + 1) of \(entries.count)|common \(common ?? "-")")
            } else { note("farphrase: none") }
        case "order":      orderWindow(obj)
        case "findnext":
            // {"probe":"findnext","back":true} is ⇧⌘G, Find Previous.
            let phrase = (obj["text"] as? String) ?? ""
            if obj["back"] as? Bool == true { model.findPreviousRequest = UUID() } else { model.findNextRequest = UUID() }
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(4000))
                guard let self else { return }
                self.note("findnext\(obj["back"] as? Bool == true ? " back" : "") “\(phrase)”: match on screen: \(self.phraseOnScreen(phrase)); " + self.threadState())
            }
        case "onscreen":   note("onscreen “\((obj["text"] as? String) ?? "")”: "
                                + "\(phraseOnScreen((obj["text"] as? String) ?? "")); " + threadState()
                                + "; " + phrasePlaces((obj["text"] as? String) ?? ""))
        default:           note("probe: unknown “\(which)”")
        }
    }

    // MARK: - The pointer, inside the window

    /// A click or a drag at window points measured from the top-left corner — the same corner a
    /// drawn shot (`shot` with `what: drawn`) starts from, at half its pixel size. Events go to the
    /// window directly, so no Accessibility grant is involved.
    /// {"do":"probe","probe":"click","x":420,"y":310}
    /// {"do":"probe","probe":"drag","x":420,"y":310,"toX":600,"toY":330}
    private func pointer(_ obj: [String: Any], drag: Bool) {
        guard let window else { note("pointer: no window"); return }
        let height = window.frame.height
        func point(_ x: Any?, _ y: Any?) -> NSPoint {
            NSPoint(x: (x as? Double) ?? Double((x as? Int) ?? 0), y: height - ((y as? Double) ?? Double((y as? Int) ?? 0)))
        }
        let start = point(obj["x"], obj["y"])
        let end = drag ? point(obj["toX"], obj["toY"]) : start
        func send(_ type: NSEvent.EventType, _ at: NSPoint) {
            guard let e = NSEvent.mouseEvent(with: type, location: at, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                             windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                             clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1) else { return }
            window.sendEvent(e)
        }
        // A covered window does not redraw, and a view that has not been drawn does not take a
        // click: up for the length of the gesture, never key, then back.
        window.orderFrontRegardless()
        Task { @MainActor [weak self] in
            defer { window.orderBack(nil) }
            try? await Task.sleep(for: .milliseconds(400))
            send(.leftMouseDown, start)
            if drag {
                let steps = 16
                for i in 1...steps {
                    let t = CGFloat(i) / CGFloat(steps)
                    send(.leftMouseDragged, NSPoint(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t))
                    try? await Task.sleep(for: .milliseconds(16))
                }
            } else {
                try? await Task.sleep(for: .milliseconds(60))
            }
            send(.leftMouseUp, end)
            self?.note(drag ? "drag: \(start) → \(end)" : "click: \(start)")
        }
    }

    /// A key to the window's first responder: {"do":"probe","probe":"key","chars":"z","command":true}
    private func key(_ obj: [String: Any]) {
        guard let window else { note("key: no window"); return }
        let chars = (obj["chars"] as? String) ?? ""
        var flags: NSEvent.ModifierFlags = []
        if obj["command"] as? Bool == true { flags.insert(.command) }
        if obj["shift"] as? Bool == true { flags.insert(.shift) }
        let code = UInt16((obj["code"] as? Int) ?? 0)
        var byMenu = false
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            guard let e = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags,
                                           timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                           context: nil, characters: chars, charactersIgnoringModifiers: chars,
                                           isARepeat: false, keyCode: code) else { continue }
            if flags.contains(.command), type == .keyDown, NSApp.mainMenu?.performKeyEquivalent(with: e) == true {
                byMenu = true
                continue
            }
            window.sendEvent(e)
        }
        note("key: \(chars) \(flags.rawValue) menu=\(byMenu)")
    }

    /// The menu bar item a key equivalent belongs to, chosen the way the press chooses it — by
    /// the key, with the item's own enabled state — so a window behind his, which no keyboard
    /// reaches, can still be driven by its shortcuts: {"do":"probe","probe":"menuitem","key":"g","shift":true}
    private func menuItem(_ obj: [String: Any], _ m: AppModel) {
        let key = ((obj["key"] as? String) ?? "").lowercased()
        let shift = obj["shift"] as? Bool == true
        func walk(_ menu: NSMenu) -> (NSMenu, Int)? {
            menu.update()
            for (index, item) in menu.items.enumerated() {
                if let sub = item.submenu, let hit = walk(sub) { return hit }
                let mods = item.keyEquivalentModifierMask
                let equivalent = item.keyEquivalent
                let wantsShift = mods.contains(.shift) || equivalent != equivalent.lowercased()
                if mods.contains(.command), equivalent.lowercased() == key, wantsShift == shift {
                    return (menu, index)
                }
            }
            return nil
        }
        guard let main = NSApp.mainMenu, let (menu, index) = walk(main) else {
            note("menuitem: nothing in the menu bar answers ⌘\(shift ? "⇧" : "")\(key)"); return
        }
        let item = menu.items[index]
        guard item.isEnabled else {
            let why = 
                "bar open \(m.findBarOpen), reachable \(m.conversationFindReachable), product \(m.route.productID != nil)/\(m.selectedProduct != nil), "
                + "full screen \(m.fullScreenSurfacePresented), search \(m.searchPresented), sheet \(m.productSheet != nil), task \(m.taskDetailID != nil), "
                + "renaming \(m.renamingProductID != nil)/\(m.renamingChatID != nil), preview \(m.webPreview != nil)"
            note("menuitem: «\(item.title)» is disabled — \(why)"); return
        }
        menu.performActionForItem(at: index)
        note("menuitem: «\(item.title)» chosen by ⌘\(shift ? "⇧" : "")\(key)")
    }

    // MARK: - A chat's run, as the run view reads it

    /// What the run view would draw for the open chat, and every step it took to get there.
    private func runState(_ model: AppModel) async -> String {
        guard let productID = model.route.productID ?? model.selectedProductID,
              let chatID = model.conversations.displayedChatID(for: productID) else { return "no chat open" }
        guard let binding = model.conversations.chat(id: chatID)?.session else { return "chat \(chatID) has no session" }
        let events = await model.client.runEvents(projectPath: binding.projectPath, runID: binding.activeRunID)
        let ids = model.conversations.entries(inChat: chatID).filter { $0.kind == .user }.map(\.id.uuidString)
        let latest = RunReducer.latestMessage(in: events, among: ids)
        await model.refreshChatRun(chatID: chatID)
        let run = model.chatRuns[chatID]
        return "path=\(binding.projectPath) events=\(events.count) users=\(ids.count) latest=\(latest ?? "-") "
            + "document=\(run?.document?.id ?? "-") overall=\(run.map { "\($0.graph.overall)" } ?? "-")"
    }

    // MARK: - Found by what it says

    /// What the app's own accessibility tree says is on screen — this window, its sheets and its
    /// popovers — with where it is. In-process, so no Accessibility grant is needed to read it.
    private func labelled() -> [(window: NSWindow, object: AnyObject, label: String, role: String, frame: NSRect)] {
        NSApp.setValue(true, forKey: "accessibilityEnhancedUserInterface")
        var out: [(NSWindow, AnyObject, String, String, NSRect)] = []
        func walk(_ e: Any, _ w: NSWindow, _ depth: Int) {
            guard depth < 60 else { return }
            let o = e as AnyObject
            let label = [(o.accessibilityLabel?() as String?) ?? "", (o.accessibilityTitle?() as String?) ?? "",
                         (o.accessibilityPlaceholderValue?() as String?) ?? ""].filter { !$0.isEmpty }.joined(separator: " | ")
            let role = (o.accessibilityRole?() as NSAccessibility.Role?)?.rawValue ?? ""
            if !label.isEmpty { out.append((w, o, label, role, o.accessibilityFrame?() ?? .zero)) }
            for c in (o.accessibilityChildren?() as [Any]?) ?? [] { walk(c, w, depth + 1) }
        }
        let main = window
        let front = NSApp.windows.filter { $0.isVisible && $0 !== main && ($0.sheetParent === main || String(describing: type(of: $0)).contains("Popover")) }
        for w in front + [main].compactMap({ $0 }) { walk(w, w, 0) }
        return out
    }

    private func find(_ obj: [String: Any]) -> (window: NSWindow, object: AnyObject, label: String, role: String, frame: NSRect)? {
        let wanted = (obj["label"] as? String) ?? ""
        let exact = obj["exact"] as? Bool == true
        let role = obj["role"] as? String
        let all = labelled().filter { role == nil || $0.role == role }
        return all.first { exact ? $0.label == wanted : $0.label.hasPrefix(wanted) }
    }

    /// A click where the named thing is, into the window it is in.
    private func press(_ obj: [String: Any]) {
        guard let hit = find(obj) else { note("press: nothing says «\((obj["label"] as? String) ?? "")»"); return }
        let at = hit.window.convertPoint(fromScreen: NSPoint(x: hit.frame.midX, y: hit.frame.midY))
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            guard let e = NSEvent.mouseEvent(with: type, location: at, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                             windowNumber: hit.window.windowNumber, context: nil, eventNumber: 0,
                                             clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1) else { continue }
            hit.window.sendEvent(e)
        }
        note("press: «\(hit.label.prefix(60))» \(hit.role)")
    }

    /// The named field takes the keyboard and the text arrives through the text input system,
    /// where a person's typing ends up.
    private func enter(_ obj: [String: Any]) {
        guard let hit = find(obj) else { note("enter: nothing says «\((obj["label"] as? String) ?? "")»"); return }
        let text = (obj["text"] as? String) ?? ""
        if let view = hit.object as? NSView { hit.window.makeFirstResponder(view) }
        guard let field = hit.window.firstResponder as? NSTextView else { note("enter: «\(hit.label)» did not take the keyboard"); return }
        field.insertText(text, replacementRange: field.selectedRange())
        note("enter: \(text.count) characters into «\(hit.label.prefix(40))»")
    }

    // MARK: - The sidebar's rows

    /// One row of the AppKit sidebar, found by the start of its title:
    /// {"do":"probe","probe":"sidebar","title":"Ship 2.4","hover":true}            — the pointer over it
    /// {"do":"probe","probe":"sidebar","title":"Ship 2.4","menu":true}             — its context menu's items
    /// {"do":"probe","probe":"sidebar","title":"Ship 2.4","choose":"Archive chat…"} — one of them chosen
    /// {"do":"probe","probe":"sidebar","title":"Ship 2.4","click":"row|icon|first|second"}
    /// {"do":"probe","probe":"sidebar","alert":"Cancel|Archive"}                   — a button of the sheet up
    /// {"do":"probe","probe":"sidebar","top":true}                                  — the list scrolled to its top
    /// {"do":"probe","probe":"sidebar","rows":true}                                 — every row shown, with its title
    /// (chat ids for "mark": the `where` probe gives the open one)
    /// {"do":"probe","probe":"sidebar","chat":"<id>","mark":"working|failed|clear"} — a chat's state as
    /// the engine would set it (a message being sent; an error), to see its mark drawn.
    private func driveSidebar(_ obj: [String: Any], _ model: AppModel) {
        if let mark = obj["mark"] as? String, let raw = obj["chat"] as? String, let id = UUID(uuidString: raw) {
            model.sendingChatIDs.remove(id)
            model.chatErrors[id] = nil
            switch mark {
            case "working": model.sendingChatIDs.insert(id)
            case "failed":  model.chatErrors[id] = "TestDrive: a failed turn, to see its mark"
            default: break
            }
            note("sidebar mark: \(id.uuidString.prefix(8)) \(mark)"); return
        }
        let cells = views(NSView.self, in: window?.contentView).compactMap { $0 as? SidebarDriven }
        if obj["top"] as? Bool == true {
            views(SidebarTableView.self, in: window?.contentView).first?.scrollRowToVisible(0)
            note("sidebar top"); return
        }
        if obj["rows"] as? Bool == true {
            note("sidebar rows: " + cells.map(\.driveTitle).joined(separator: " | ")); return
        }
        if let button = obj["alert"] as? String {
            guard let sheet = window?.attachedSheet,
                  let hit = views(NSButton.self, in: sheet.contentView).first(where: { $0.title == button }) else {
                note("sidebar alert: no sheet with «\(button)»"); return
            }
            hit.performClick(nil)
            note("sidebar alert: pressed «\(button)»"); return
        }
        let title = (obj["title"] as? String) ?? ""
        let found = sidebarRow(title, among: cells)
        guard let cell = found else {
            note("sidebar: no row «\(title)»"); return
        }
        if let on = obj["hover"] as? Bool {
            cells.forEach { $0.driveHover(false) }
            cell.driveHover(on)
            note("sidebar hover: «\(cell.driveTitle.prefix(40))» \(on)"); return
        }
        if obj["menu"] as? Bool == true {
            let items = cell.driveMenu()?.items.map { $0.isSeparatorItem ? "—" : $0.title } ?? []
            note("sidebar menu: «\(cell.driveTitle.prefix(40))»: " + items.joined(separator: " | ")); return
        }
        if let choose = obj["choose"] as? String {
            guard let menu = cell.driveMenu(), let i = menu.items.firstIndex(where: { $0.title == choose }) else {
                note("sidebar choose: no «\(choose)» in «\(cell.driveTitle.prefix(40))»"); return
            }
            menu.performActionForItem(at: i)
            note("sidebar choose: «\(choose)» in «\(cell.driveTitle.prefix(40))»"); return
        }
        let part = (obj["click"] as? String) ?? "row"
        cell.driveClick(part)
        note("sidebar click: \(part) of «\(cell.driveTitle.prefix(40))»")
    }

    /// The sidebar row whose title starts so; a row scrolled out of sight is brought into view
    /// first, as he would scroll to it.
    private func sidebarRow(_ title: String, among shown: [SidebarDriven]? = nil) -> SidebarDriven? {
        guard !title.isEmpty else { return nil }
        let cells = shown ?? views(NSView.self, in: window?.contentView).compactMap { $0 as? SidebarDriven }
        if let hit = cells.first(where: { $0.driveTitle.hasPrefix(title) }) { return hit }
        // Found in the list's rows, not by making a cell for each: a product of hundreds of chats
        // unfolded would be measured making them all.
        guard let table = views(SidebarTableView.self, in: window?.contentView).first,
              let list = table.delegate as? SidebarListCoordinator,
              let row = list.rows.firstIndex(where: { Self.sidebarTitle($0)?.hasPrefix(title) == true }) else { return nil }
        table.scrollRowToVisible(row)
        table.layoutSubtreeIfNeeded()
        return table.view(atColumn: 0, row: row, makeIfNecessary: true) as? SidebarDriven
    }

    private static func sidebarTitle(_ row: SidebarRow) -> String? {
        switch row.kind {
        case .product(let line): line.name
        case .chat(let line), .agentChat(let line): line.title
        case .run(let line): line.title
        case .archived(let line): line.title
        // The fold rows by the words their cells show (SidebarCells).
        case .productsHeader: String(localized: "Products")
        case .agentHeader: String(localized: "Agent's chats")
        case .runsHeader: String(localized: "Automations")
        case .archivesHeader: String(localized: "Archives")
        case .more(_, let expanded, _): expanded ? String(localized: "Show less") : String(localized: "Show more")
        case .moreAgentChats(_, let all): all ? String(localized: "Show fewer") : String(localized: "Show all")
        case .moreRuns(_, let all, let total): all ? String(localized: "Show fewer") : Fmt.count("Show all %lld runs", total)
        }
    }

    private func pressSidebarRow(_ title: String) {
        guard let cell = sidebarRow(title) else { note("press: no sidebar row «\(title)»"); return }
        cell.driveClick("row")
    }

    // MARK: - The window and what is in it

    private var window: NSWindow? {
        NSApp.windows.first { MainWindow.isMain($0) && $0.isVisible } ?? NSApp.windows.first { $0.isVisible }
    }

    private func views<T: NSView>(_ type: T.Type, in root: NSView?) -> [T] {
        guard let root else { return [] }
        var out: [T] = []
        var stack: [NSView] = [root]
        while let view = stack.popLast() {
            // A thread kept for a chat he opened earlier is in the window too, out of sight:
            // nothing in it is what a person sees.
            if view !== root, view.isHidden || view.alphaValue < 0.01 || (view.layer?.opacity ?? 1) < 0.01 { continue }
            if let hit = view as? T { out.append(hit) }
            stack.append(contentsOf: view.subviews)
        }
        return out
    }

    /// The conversation's own scroll view: the tallest document in the window.
    private var thread: NSScrollView? {
        // Not the sidebar's list, which is the tallest document of all once a product of hundreds
        // of chats is unfolded.
        views(NSScrollView.self, in: window?.contentView)
            .filter { !($0.documentView is SidebarTableView) }
            .max { ($0.documentView?.frame.height ?? 0) < ($1.documentView?.frame.height ?? 0) }
    }

    private func threadState() -> String {
        guard let scroll = thread, let doc = scroll.documentView else { return "no thread" }
        let visible = scroll.contentView.documentVisibleRect
        let fromBottom = doc.isFlipped ? doc.frame.height - visible.maxY : visible.minY
        return "content \(Int(doc.frame.height)) pt, viewport \(Int(visible.height)) pt, "
            + "offset \(Int(visible.minY)), \(Int(max(0, fromBottom))) pt from the end"
    }

    /// The composer's text view: the editable one.
    private var composerText: NSTextView? {
        views(NSTextView.self, in: window?.contentView).first { $0.isEditable && $0.isFieldEditor == false }
    }

    private func composerHeight() -> String {
        guard let text = composerText, let scroll = text.enclosingScrollView else { return "no composer" }
        let lines = text.string.split(separator: "\n", omittingEmptySubsequences: false).count
        return "field \(Int(scroll.frame.height)) pt tall, width \(Int(scroll.frame.width)) pt, "
            + "\(lines) line(s) of text, scrolls inside: \(scroll.hasVerticalScroller)"
    }

    // MARK: - Probes

    /// Select everything in the longest answer on screen and copy it, the way ⌘A ⌘C would — then
    /// put back whatever was on the clipboard before.
    private func selectAndCopy() {
        let prose = views(ProseNSTextView.self, in: window?.contentView)
        guard let longest = prose.max(by: { $0.string.count < $1.string.count }) else {
            note("selectcopy: no answer text on screen"); return
        }
        let board = NSPasteboard.general
        let saved = board.pasteboardItems?.compactMap { item -> NSPasteboardItem? in
            let copy = NSPasteboardItem()
            for type in item.types { if let data = item.data(forType: type) { copy.setData(data, forType: type) } }
            return copy
        } ?? []
        window?.makeFirstResponder(longest)
        longest.selectAll(nil)
        let selected = longest.selectedRange()
        longest.copy(nil)
        let copied = board.string(forType: .string) ?? ""
        let paragraphs = copied.components(separatedBy: "\n").filter { !$0.isEmpty }.count
        note("selectcopy: \(prose.count) answer text view(s) on screen; one selection covers "
             + "\(selected.length) of \(longest.string.utf16.count) characters; copied \(copied.count) "
             + "characters in \(paragraphs) non-empty lines; bullets: \(copied.contains("• ")); "
             + "numbered: \(copied.range(of: #"(?m)^\s*\d+\. "#, options: .regularExpression) != nil)\n"
             + "----- copied, first 600 characters -----\n\(copied.prefix(600))\n-----")
        board.clearContents()
        if !saved.isEmpty { board.writeObjects(saved) }
    }

    /// What a finished dictation does: words appended to the open chat's field from outside it.
    private func dictateIntoField(_ obj: [String: Any], _ model: AppModel) {
        guard let product = productNamed(obj["product"] as? String, model) else { return }
        let text = (obj["text"] as? String) ?? Self.longDictation
        if obj["clear"] as? Bool == true { model.setDraftText("", for: product.id) }
        model.appendToDraft(text, slot: model.draftSlot(for: product.id))
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            self?.note("draft: " + (self?.composerHeight() ?? ""))
        }
    }

    private func resizeWindow(_ obj: [String: Any], _ model: AppModel) {
        guard let window, let width = obj["width"] as? Double else { note("width: needs a width"); return }
        var frame = window.frame
        frame.size.width = width
        // A height too, when asked: a build that remembers another window size otherwise measures
        // a different thread — 612 pt of it showed only a question card and no answer text.
        if let height = obj["height"] as? Double {
            frame.origin.y += frame.size.height - height
            frame.size.height = height
        }
        let beat = Heartbeat()
        beat.start()
        let started = Date()
        window.setFrame(frame, display: true, animate: false)
        let laidOut = Date().timeIntervalSince(started)
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(1500))
            let worst = beat.stop()
            self?.note("width \(Int(width)): resize took \(Int(laidOut * 1000)) ms, longest main-thread "
                       + "stall \(Int(worst * 1000)) ms; " + (self?.composerHeight() ?? "")
                       + "; " + (self?.threadState() ?? ""))
        }
    }

    private func scrollThreadToTop() {
        guard let scroll = thread, let doc = scroll.documentView else { note("scrolltop: no thread"); return }
        let top = doc.isFlipped ? NSPoint(x: 0, y: 0)
            : NSPoint(x: 0, y: doc.frame.height - scroll.contentView.bounds.height)
        scroll.contentView.scroll(to: top)
        scroll.reflectScrolledClipView(scroll.contentView)
        note("scrolltop: " + threadState())
    }

    /// An answer written into the open chat ten times a second, the way the engine streams one,
    /// while a heartbeat measures how long the main thread goes without answering.
    private func streamAnswer(_ obj: [String: Any], _ model: AppModel) {
        guard let product = productNamed(obj["product"] as? String, model) else { return }
        let seconds = (obj["seconds"] as? Double) ?? 8
        let chat = model.conversations.currentChat(for: product.id)
        let turn = model.conversations.beginForemanTurn(productID: product.id, chatID: chat.id)
        let before = threadState()
        let sidebarBefore = SidebarListCoordinator.counters
        let beat = Heartbeat()
        beat.start()
        Task { @MainActor [weak self] in
            var text = ""
            let started = Date()
            var chunks = 0
            while Date().timeIntervalSince(started) < seconds {
                chunks += 1
                text += chunks % 6 == 0
                    ? "\n\n- пункт \(chunks): перевіряю, що тред встигає за відповіддю\n"
                    : "Шматок \(chunks) відповіді, що надходить потоком. "
                model.conversations.updateBlocks(entryID: turn, blocks: [.markdown(id: "m", text)],
                                                 text: text, persist: true)
                try? await Task.sleep(for: .milliseconds(100))
            }
            model.conversations.setTurnFinished(entryID: turn, true)
            try? await Task.sleep(for: .milliseconds(600))
            let worst = beat.stop()
            // What the answer cost the sidebar: how often its rows were built and how many of them
            // were drawn again. A row's title or mark did not change while the answer streamed.
            let sidebar = SidebarListCoordinator.counters
            self?.note("stream: \(chunks) chunks in \(Int(seconds)) s into a thread of "
                       + "\(model.visibleEntries(inChat: chat.id).count) messages; longest main-thread "
                       + "stall \(Int(worst * 1000)) ms; sidebar built \(sidebar.builds - sidebarBefore.builds) times, "
                       + "rows redrawn \(sidebar.rowsChanged - sidebarBefore.rowsChanged), "
                       + "cells configured \(sidebar.cellsShown - sidebarBefore.cellsShown)"
                       + "\n  before: \(before)\n  after:  \(self?.threadState() ?? "")")
        }
    }

    /// An answer written the way Claude writes one: into the session's transcript, which the chat's
    /// feed reads every second. `transcript` is a copy of a real long one; the feed first reads it
    /// whole (every turn handed to the chat once), then for `seconds` a step or a line of text is
    /// written into it every 100 ms. Says how many turns each hand-over carried and the longest stall.
    ///     {"do":"probe","probe":"feed","product":"…","transcript":"/path/copy.jsonl","seconds":20}
    private func feedAnswer(_ obj: [String: Any], _ model: AppModel) {
        guard let product = productNamed(obj["product"] as? String, model),
              let path = obj["transcript"] as? String else { note("feed: needs product and transcript"); return }
        let seconds = (obj["seconds"] as? Double) ?? 20
        // How long after the reading the writing starts: a profiler attached meanwhile sees its start.
        let after = (obj["after"] as? Double) ?? 2
        let url = URL(fileURLWithPath: path)
        let chat = model.conversations.currentChat(for: product.id)
        let feed = ChatTranscriptFeed(chatID: chat.id, productID: product.id, sessionID: "perf-feed",
                                      transcript: url, store: model.conversations)
        // The transcript's size before anything is written: the first reading is whole once the
        // feed has read up to it.
        let sizeAtStart = ((try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? NSNumber)?.uint64Value ?? 0
        // A word only this run writes, looked for in the open thread at the end.
        let token = "perfmark" + String(UUID().uuidString.prefix(8)).lowercased()
        Task { @MainActor [weak self] in
            let readStart = Date()
            feed.start()
            while feed.publishes == 0 && Date().timeIntervalSince(readStart) < 300 {
                try? await Task.sleep(for: .milliseconds(100))
            }
            while feed.publishes > 0 && feed.readOffset < sizeAtStart && Date().timeIntervalSince(readStart) < 300 {
                try? await Task.sleep(for: .milliseconds(100))
            }
            let firstTurns = feed.publishedTurns
            let readBytes = feed.readOffset
            let readIn = Date().timeIntervalSince(readStart)
            guard feed.publishes > 0 else {
                feed.stop()
                self?.note("feed: failed — the transcript was not read in \(Int(readIn)) s"); return
            }
            self?.note("feed: read whole — \(firstTurns) turns, \(readBytes) of \(sizeAtStart) bytes, in \(Int(readIn * 1000)) ms; writing in \(Int(after)) s")
            try? await Task.sleep(for: .seconds(after))
            // The week read at launch lands once and redraws what reads the settings it writes:
            // a launch's work, measured with the launch, not with the writing.
            let weekWait = Date()
            while (model.weekCollectedAt == nil || model.weekTask != nil) && Date().timeIntervalSince(weekWait) < 120 {
                try? await Task.sleep(for: .milliseconds(200))
            }
            try? await Task.sleep(for: .milliseconds(500))
            let publishesBefore = feed.publishes
            let turnsBefore = feed.publishedTurns
            feed.mostPublishedTurns = 0
            let shown = model.conversations.displayedChatID(for: product.id) == chat.id
            // What the chat shows of the turn being written: its words and steps, before and after.
            @MainActor func lastTurn() -> Int {
                guard let last = model.visibleEntries(inChat: chat.id).last(where: { $0.kind == .foreman })
                else { return 0 }
                return last.text.count + last.blocks.count
            }
            // Read before the heartbeat starts: walking the chat for its last turn is the probe's
            // own work, and it held the main thread at the heartbeat's first beat (77 ms, 24 Dec).
            let shownBefore = lastTurn()
            // Said the moment it starts, so a sampler outside starts with the writing.
            self?.note("feed: writing starts")
            let beat = Heartbeat()
            beat.start()
            let started = Date()
            // Written off the main thread, as Claude's own process writes the transcript: written
            // from it, the first line (a date formatter made, a 170 MB file opened) held the main
            // thread that the app is measured by (24 Dec).
            let writer = Task.detached { () -> Int in
                var n = 0, written = 0
                while Date().timeIntervalSince(started) < seconds {
                    n += 1
                    let stamp = ISO8601DateFormatter.string(from: Date(), timeZone: .gmt,
                                                            formatOptions: [.withInternetDateTime, .withFractionalSeconds])
                    // A step, its result on the next line (as Claude's tools answer), then words.
                    let line: [String: Any]
                    if n % 3 == 1, n > 1 {
                        line = ["type": "user", "timestamp": stamp, "uuid": UUID().uuidString, "sessionId": "perf-feed",
                                "message": ["role": "user", "content": [["type": "tool_result", "tool_use_id": "perf-tool-\(n - 1)",
                                                                         "content": "step \(n - 1) done"]]]]
                    } else {
                        let block: [String: Any] = n % 3 == 0
                            ? ["type": "tool_use", "id": "perf-tool-\(n)", "name": "Bash",
                               "input": ["command": "ls step \(n)", "description": "Step \(n) of the answer"]]
                            : ["type": "text", "text": "Шматок \(n) відповіді \(token), яку Claude пише в журнал сесії. "]
                        line = ["type": "assistant", "timestamp": stamp, "uuid": UUID().uuidString,
                                "sessionId": "perf-feed",
                                "message": ["id": "perf-msg-\(n)", "role": "assistant", "content": [block]]]
                    }
                    if var data = try? JSONSerialization.data(withJSONObject: line) {
                        data.append(0x0A)
                        if let handle = try? FileHandle(forWritingTo: url) {
                            // Only a line that went into the file is counted.
                            do { _ = try handle.seekToEnd(); try handle.write(contentsOf: data); written += 1 } catch {}
                            try? handle.close()
                        }
                    }
                    try? await Task.sleep(for: .milliseconds(100))
                }
                return written
            }
            while Date().timeIntervalSince(started) < seconds {
                try? await Task.sleep(for: .milliseconds(100))
            }
            let n = await writer.value
            let writeEnded = Date()
            try? await Task.sleep(for: .milliseconds(1500))
            // The new answer's own words drawn in the open thread.
            let seen = self.map { me in
                me.views(ProseNSTextView.self, in: me.thread).contains { $0.window != nil && $0.string.contains(token) }
            } ?? false
            let most = feed.mostPublishedTurns
            let r = beat.report()
            let publishes = feed.publishes - publishesBefore
            let turns = feed.publishedTurns - turnsBefore
            let grown = lastTurn() - shownBefore
            feed.stop()
            self?.note("feed: writing from \(started.timeIntervalSince1970) to "
                       + "\(writeEnded.timeIntervalSince1970); into the open chat: \(shown); "
                       + "the new words in the open thread: \(seen); "
                       + "the turn shown there grew by \(grown); wrote \(n) lines in \(Int(seconds)) s; "
                       + "\(publishes) hand-overs carried \(turns) turns, at most \(most) at once; "
                       + "longest main-thread stall \(r.worst * 1000) ms; hitches over 50 ms \(r.hitches); "
                       + "the longest ended \(String(format: "%.2f", beat.worstAt)) s into the writing")
        }
    }

    /// The process's footprint once freed memory is handed back: malloc keeps what was freed for a
    /// while and the footprint swings by hundreds of megabytes with it; asked to give it back
    /// first, what is left is what the app holds.
    static func footprintAfterRelief() -> String {
        malloc_zone_pressure_relief(nil, 0)
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return "unknown" }
        return "footprint \(info.phys_footprint / 1_048_576) MB after relief (\(info.phys_footprint) bytes)"
    }

    /// Open Find and type the phrase into its field, as he would.
    private func findInThread(_ obj: [String: Any], _ model: AppModel) {
        guard let phrase = obj["text"] as? String, !phrase.isEmpty else { note("find: needs text"); return }
        model.findOpenRequest = UUID()
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(600))
            guard let editor = self?.window?.firstResponder as? NSTextView else {
                self?.note("find: the find field did not take focus"); return
            }
            editor.insertText(phrase, replacementRange: editor.selectedRange())
            try? await Task.sleep(for: .milliseconds(4000))
            self?.note("find “\(phrase)”: " + (self?.threadState() ?? "")
                       + "; match on screen: \(self?.phraseOnScreen(phrase) ?? false)")
        }
    }

    /// The first answer text in the visible part of the thread, by its opening words and where its
    /// top stands from the top of what is visible: what a person reads first, to tell whether a
    /// chat came back to the place it was left at.
    private func topText() -> String {
        guard let scroll = thread else { return "no thread" }
        let viewport = scroll.convert(scroll.bounds, to: nil)
        let shown = views(ProseNSTextView.self, in: window?.contentView)
            .filter { $0.window != nil }
            .map { ($0, $0.convert($0.bounds, to: nil)) }
            .filter { $0.1.intersects(viewport) && $0.1.height > 0 }
            .sorted { $0.1.maxY > $1.1.maxY }
        guard let (text, frame) = shown.first else { return "none" }
        let words = text.string.prefix(40).replacingOccurrences(of: "\n", with: " ")
        return "«\(words)» at \(Int(viewport.maxY - frame.maxY))"
    }

    /// Where each built text holding the phrase stands against the visible part of the thread:
    /// the text's top and the phrase's own top, both measured from the top of what is visible,
    /// with what the text has marked and the anchor heights it reported.
    private func phrasePlaces(_ phrase: String) -> String {
        guard let scroll = thread else { return "no thread" }
        let viewport = scroll.convert(scroll.bounds, to: nil)
        var out: [String] = []
        for text in views(ProseNSTextView.self, in: window?.contentView) where text.window != nil {
            let range = (text.string as NSString).range(of: phrase, options: .caseInsensitive)
            guard range.location != NSNotFound, let layout = text.layoutManager,
                  let container = text.textContainer else { continue }
            let glyphs = layout.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            var rect = layout.boundingRect(forGlyphRange: glyphs, in: container)
            rect.origin.y += text.textContainerOrigin.y
            let top = text.convert(text.bounds, to: nil)
            let at = text.convert(rect, to: nil)
            out.append("text top \(Int(viewport.maxY - top.maxY)) phrase \(Int(viewport.maxY - at.maxY))"
                       + " marked \(text.marked.map { "\($0.occurrence)\($0.isActive ? "*" : "")" })"
                       + " anchors \(text.reportedAnchors.sorted { $0.key < $1.key }.map { "\($0.key):\(Int($0.value))" })")
        }
        // The result the reader stands on — the marked occurrence itself, not the first one in
        // its text — inside the visible part of the thread, below the find bar's strip.
        var active = false
        for text in views(ProseNSTextView.self, in: window?.contentView) where text.window != nil {
            guard let match = text.marked.first(where: \.isActive), let layout = text.layoutManager,
                  let container = text.textContainer else { continue }
            let glyphs = layout.glyphRange(forCharacterRange: match.range, actualCharacterRange: nil)
            var rect = layout.boundingRect(forGlyphRange: glyphs, in: container)
            rect.origin.y += text.textContainerOrigin.y
            let at = text.convert(rect, to: nil)
            if at.minY >= viewport.minY, at.maxY <= viewport.maxY - 40 { active = true }
        }
        return (out.isEmpty ? "no built text holds it" : out.joined(separator: " | "))
            + "; active match on screen: \(active)"
    }

    /// Whether an answer holding the phrase is drawn inside the visible part of the thread, with
    /// the phrase itself in view.
    private func phraseOnScreen(_ phrase: String) -> Bool {
        guard let scroll = thread else { return false }
        let viewport = scroll.convert(scroll.bounds, to: nil)
        for text in views(ProseNSTextView.self, in: window?.contentView) where text.window != nil {
            let range = (text.string as NSString).range(of: phrase, options: .caseInsensitive)
            guard range.location != NSNotFound, let layout = text.layoutManager,
                  let container = text.textContainer else { continue }
            let glyphs = layout.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            var rect = layout.boundingRect(forGlyphRange: glyphs, in: container)
            rect.origin.x += text.textContainerOrigin.x
            rect.origin.y += text.textContainerOrigin.y
            if viewport.intersects(text.convert(rect, to: nil)) { return true }
        }
        return false
    }

    /// Watches the thread frame by frame for the moment its text is gone: the visible part of the
    /// thread holding no answer at all, or scrolled past the end of what is there, or holding an
    /// answer that was never drawn. Reports how often each happened and what the first one looked
    /// like, so a scenario run beside it says whether the thread went blank and how.
    private func watchForBlankThread(_ obj: [String: Any]) {
        let seconds = (obj["seconds"] as? Double) ?? 10
        Task { @MainActor [weak self] in
            let started = Date()
            var samples = 0, empty = 0, beyond = 0, undrawn = 0, faded = 0, longest = 0, run = 0
            var first: String?
            while Date().timeIntervalSince(started) < seconds {
                guard let self else { return }
                samples += 1
                let look = self.lookAtViewport()
                if look.empty { empty += 1 }
                if look.beyond { beyond += 1 }
                if look.undrawn { undrawn += 1 }
                if look.faded { faded += 1 }
                let blank = look.empty || look.beyond || look.undrawn || look.faded
                run = blank ? run + 1 : 0
                longest = max(longest, run)
                if blank, first == nil {
                    first = String(format: "%.2f s: ", Date().timeIntervalSince(started)) + look.detail
                }
                try? await Task.sleep(for: .milliseconds(16))
            }
            self?.note("blankwatch: \(samples) frames; no answer in view \(empty), past the end \(beyond), "
                       + "answer not drawn \(undrawn), every answer in view see-through \(faded); "
                       + "longest blank stretch \(longest) frames"
                       + (first.map { "\n  first: \($0)" } ?? "")
                       + "\n  now: " + (self?.lookAtViewport().detail ?? ""))
        }
    }

    private func lookAtViewport() -> (empty: Bool, beyond: Bool, undrawn: Bool, faded: Bool, detail: String) {
        guard let scroll = thread, let doc = scroll.documentView else {
            return (false, false, false, false, "no thread")
        }
        let visible = scroll.contentView.documentVisibleRect
        let height = doc.frame.height
        // The bars over the thread — Find and the work copy above, the composer below — are insets
        // the thread scrolls under, so the visible rect runs past the content by exactly them.
        let insets = scroll.contentView.contentInsets
        let low = doc.isFlipped ? insets.top : insets.bottom
        let high = doc.isFlipped ? insets.bottom : insets.top
        let beyond = visible.minY < -low - 2 || visible.maxY > height + high + 2
        let prose = views(ProseNSTextView.self, in: doc).filter { $0.window != nil && !$0.isHiddenOrHasHiddenAncestor }
        let inView = prose.filter { visible.intersects(doc.convert($0.bounds, from: $0)) }
        // Drawn means the layer holds what the text view drew into it. A view that is in place
        // with no contents shows nothing, whatever its frame says.
        let undrawn = inView.filter { $0.layer != nil && $0.layer?.contents == nil && !$0.string.isEmpty }
        // How opaque each one really is on screen: its own alpha and its layers', all the way up to
        // the thread — what is on screen, so the presentation layer when one is animating. A row
        // left behind by a fade is in place, drawn, and invisible.
        // Walked by layer, not by view: SwiftUI fades a row on a layer of its own between the views.
        func opacity(_ view: NSView) -> CGFloat {
            var value: CGFloat = 1
            var v: NSView? = view
            while let current = v, current !== doc {
                value *= current.alphaValue
                v = current.superview
            }
            var l = view.layer
            while let layer = l, layer !== doc.layer {
                let shown = layer.presentation() ?? layer
                value *= CGFloat(shown.opacity)
                if shown.isHidden { value = 0 }
                l = layer.superlayer
            }
            return value
        }
        let seeThrough = inView.filter { opacity($0) < 0.05 }
        let detail = "content \(Int(height)) pt, visible \(Int(visible.minY))…\(Int(visible.maxY)) "
            + "(insets \(Int(insets.top))/\(Int(insets.bottom))), "
            + "\(prose.count) answer view(s) built, \(inView.count) in view, \(undrawn.count) of them undrawn, "
            + "\(seeThrough.count) see-through"
        // A thread longer than the window with no answer anywhere in view. Built or not does not
        // matter: the way it went blank was with nothing built at all around the place it stood.
        return (inView.isEmpty && height > visible.height, beyond, !undrawn.isEmpty,
                !inView.isEmpty && seeThrough.count == inView.count, detail)
    }

    /// The window behind every other one, or back in front — what happens to Bulava while he works
    /// in another app and comes back to it. {"do":"probe","probe":"order","to":"back"|"front"}
    private func orderWindow(_ obj: [String: Any]) {
        guard let window else { note("order: no window"); return }
        switch obj["to"] as? String {
        case "front": window.orderFrontRegardless()
        case "back": window.orderBack(nil)
        default: note("order: to front or back"); return
        }
        note("order \((obj["to"] as? String) ?? ""): occluded=\(!window.occlusionState.contains(.visible))")
    }

    /// A recording transcribed the way the composer does it, with the heartbeat running.
    private func transcribe(_ obj: [String: Any]) {
        guard let path = obj["path"] as? String else { note("transcribe: needs a path"); return }
        let language = (obj["language"] as? String) ?? "uk"
        let recorder = VoiceRecorder()
        let beat = Heartbeat()
        beat.start()
        let started = Date()
        Task { @MainActor [weak self] in
            let text = await recorder.transcribe(url: URL(fileURLWithPath: path), language: language)
            let worst = beat.stop()
            self?.note("transcribe: \(Int(Date().timeIntervalSince(started))) s, longest main-thread "
                       + "stall \(Int(worst * 1000)) ms, \(text?.count ?? 0) characters\n"
                       + "  \(text?.prefix(300) ?? "(nothing)")")
        }
    }

    /// A scroll by hand: the wheel events a trackpad sends, with their phases, delivered to the
    /// thread's own scroll view — the only way to tell it apart from the app scrolling itself.
    private func wheel(_ obj: [String: Any]) {
        guard let scroll = thread else { note("wheel: no thread"); return }
        let lines = Int32((obj["lines"] as? Int) ?? 40)
        let steps = 12
        let send: (CGEvent) -> Void = { event in
            if let ns = NSEvent(cgEvent: event) { scroll.scrollWheel(with: ns) }
        }
        let start = scroll.contentView.bounds.minY
        Task { @MainActor [weak self] in
            for step in 0...(steps + 1) {
                guard let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                                          wheel1: step == 0 || step > steps ? 0 : lines * 10,
                                          wheel2: 0, wheel3: 0) else { continue }
                // 1 began, 2 changed, 4 ended — kCGScrollPhase*.
                event.setIntegerValueField(.scrollWheelEventScrollPhase,
                                           value: step == 0 ? 1 : (step > steps ? 4 : 2))
                send(event)
                try? await Task.sleep(for: .milliseconds(16))
            }
            // The fling after the fingers lift, as a trackpad sends it: momentum begin, a few
            // shrinking steps, end.
            for (index, delta) in [Int32(60), 30, 12, 0].enumerated() {
                guard let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                                          wheel1: delta, wheel2: 0, wheel3: 0) else { continue }
                event.setIntegerValueField(.scrollWheelEventScrollPhase, value: 0)
                event.setIntegerValueField(.scrollWheelEventMomentumPhase,
                                           value: index == 0 ? 1 : (delta == 0 ? 3 : 2))
                send(event)
                try? await Task.sleep(for: .milliseconds(16))
            }
            // A scroll view that scrolls on a thread of its own (responsive scrolling — the AppKit
            // thread table has it) takes no notice of a wheel handed to it directly: its events come
            // from the system's event stream. Then the same distance is scrolled the way such a
            // scroll moves the view, a step per frame, and what the app does as rows come into view
            // is what is measured.
            if abs(scroll.contentView.bounds.minY - start) < 1 {
                let total = CGFloat(lines * 10 * Int32(steps) + 102)
                let frames = 16
                for i in 1...frames {
                    let doc = scroll.documentView?.frame.height ?? 0
                    let top = -scroll.contentInsets.top
                    let bottom = max(top, doc + scroll.contentInsets.bottom - scroll.contentView.bounds.height)
                    let y = min(bottom, max(top, scroll.contentView.bounds.minY - total / CGFloat(frames)))
                    scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
                    scroll.reflectScrolledClipView(scroll.contentView)
                    _ = i
                    try? await Task.sleep(for: .milliseconds(16))
                }
            }
            try? await Task.sleep(for: .milliseconds(300))
            self?.note("wheel: " + (self?.threadState() ?? ""))
        }
    }

    /// What a person feels as lag, counted: the main thread's stalls while one action runs and
    /// for `seconds` after it. A frame is 16 ms; a stall over 50 ms is a visible hitch.
    ///
    /// The answer carries the request's `rid`, and says whether the action did what it was for — the
    /// chat asked for is the one on screen, the thread moved — so a measurement of nothing never
    /// reads as a fast one: "perf <rid> <action> ok|failed: …".
    private func measure(_ obj: [String: Any], _ model: AppModel) {
        let action = (obj["action"] as? String) ?? ""
        let rid = (obj["rid"] as? String) ?? "-"
        let seconds = (obj["seconds"] as? Double) ?? 4
        let startScroll = thread
        let startOffset = startScroll.map { $0.contentView.documentVisibleRect.minY }
        let beat = Heartbeat()
        beat.start()
        let started = Date()
        var wanted: Chat?
        var wantedRoute: Route?
        switch action {
        case "chat":  wanted = openChat(obj, model)
        case "press":
            // The chat opened as he opens it: its row in the sidebar pressed, through the row's own
            // action — {"action":"press","title":"<start of its title>","id":"<chat id>"}.
            if let raw = obj["id"] as? String, let id = UUID(uuidString: raw) {
                wanted = model.conversations.chat(id: id)
            }
            pressSidebarRow((obj["title"] as? String) ?? "")
        case "wheel": wheel(obj)
        case "section":
            // What the sidebar's own buttons call, so the cost measured is the cost of a click:
            // {"action":"section","to":"browser|pipelines|automations"} · {"to":"chat","id":"…"}
            switch (obj["to"] as? String) ?? "" {
            case "browser":     model.openBrowser(); wantedRoute = .browser
            case "pipelines":   model.openPipelines(); wantedRoute = .pipelines
            case "automations": model.openAutomations(); wantedRoute = .automations
            case "chat":
                if let raw = obj["id"] as? String, let id = UUID(uuidString: raw),
                   let chat = model.conversations.chat(id: id) {
                    model.openChat(chat); wanted = chat; wantedRoute = .product(chat.productID)
                }
            default: break
            }
        default:      break
        }
        let call = Date().timeIntervalSince(started)
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard let self else { return }
            let r = beat.report()
            let did: Bool
            var what = ""
            switch action {
            case "chat", "press":
                // The model says the chat is open, AND the thread on screen shows its words.
                let shown = wanted.flatMap { model.conversations.displayedChatID(for: $0.productID) }
                let drawn = wanted.map { self.threadShows(model.visibleEntries(inChat: $0.id)) } ?? false
                did = wanted != nil && shown == wanted?.id && drawn
                what = "chat \(wanted?.id.uuidString ?? "none") open: \(shown == wanted?.id && wanted != nil), "
                     + "its text in the thread: \(drawn); "
            case "wheel":
                // The same thread at both ends of the measurement, and it moved.
                let endScroll = self.thread
                let same = startScroll != nil && endScroll === startScroll
                let endOffset = endScroll.map { $0.contentView.documentVisibleRect.minY }
                let moved = (same ? zip([startOffset], [endOffset]).compactMap { a, b in
                    a.flatMap { x in b.map { abs($0 - x) } } }.first : nil) ?? -1
                did = same && moved >= 1
                what = same ? "moved \(Int(moved)) pt; " : "the thread was replaced or gone; "
            case "rest":
                // Nothing done: the main thread is watched while the app's own work goes on — the
                // open chat's feed folding its transcript, the polls, the history being written.
                did = true
                what = "at rest; "
            case "section":
                // The route the click asked for, and — for a chat — its words drawn in the thread.
                let routed = wantedRoute != nil && model.route == wantedRoute
                let drawn = wanted.map { self.threadShows(model.visibleEntries(inChat: $0.id)) }
                did = routed && (drawn ?? true)
                what = "section \((obj["to"] as? String) ?? "?") routed: \(routed)"
                     + (drawn.map { ", its text in the thread: \($0)" } ?? "") + "; "
            default:
                did = false
                what = "unknown action; "
            }
            self.note("perf \(rid) \(action) \(did ? "ok" : "failed"): " + what
                      + "call \(Int(call * 1000)) ms; worst stall \(Int(r.worst * 1000)) ms; "
                      + "hitches over 50 ms \(r.hitches), stalled \(Int(r.stalled * 1000)) ms in all")
        }
    }

    /// Whether an answer drawn in the thread's viewport is one of these entries: a line of a visible
    /// answer, looked up in them the way Find looks (rendered, markup aside).
    private func threadShows(_ entries: [ConversationEntry]) -> Bool {
        guard let scroll = thread, !entries.isEmpty else { return false }
        let viewport = scroll.convert(scroll.bounds, to: nil)
        for text in views(ProseNSTextView.self, in: scroll) where text.window != nil {
            guard viewport.intersects(text.convert(text.bounds, to: nil)) else { continue }
            for line in text.string.split(separator: "\n") {
                let words = line.split(separator: " ").prefix(4)
                guard words.count == 4 else { continue }
                let phrase = words.joined(separator: " ")
                if !ConversationFind.places(in: entries, query: phrase, explained: [:]).isEmpty { return true }
            }
        }
        return false
    }

    /// By `id` when given (exact), else the first chat whose title contains `title`.
    @discardableResult
    private func openChat(_ obj: [String: Any], _ model: AppModel) -> Chat? {
        let chat: Chat?
        if let raw = obj["id"] as? String, let id = UUID(uuidString: raw) {
            chat = model.conversations.chat(id: id)
        } else if let title = obj["title"] as? String {
            chat = model.conversations.chats.first(where: { $0.title.localizedCaseInsensitiveContains(title) })
        } else {
            chat = nil
        }
        guard let chat else { note("chat: none like that"); return nil }
        model.open(product: chat.productID)
        model.conversations.open(chat.id, for: chat.productID)
        note("chat: opened “\(chat.title)” — \(model.visibleEntries(inChat: chat.id).count) messages")
        return chat
    }

    /// Where a click landed: the route, the conversation on screen and the thread's own words, and
    /// whether the thread's AppKit views can be seen at all — a conversation kept under a section
    /// must be invisible through and through, without the keyboard, its find bar or his typing.
    private func whereNow(_ model: AppModel) -> String {
        let pid = model.route.productID
        let chat = pid.flatMap { model.conversations.displayedChatID(for: $0) }
        let drawn = chat.map { threadShows(model.visibleEntries(inChat: $0)) }
        var seen = 0, total = 0
        if let root = window?.contentView {
            for text in views(ProseNSTextView.self, in: root) where text.window != nil {
                total += 1
                var v: NSView? = text, alpha: CGFloat = 1, hidden = false
                while let cur = v {
                    if cur.isHidden { hidden = true }
                    alpha *= cur.alphaValue * CGFloat(cur.layer?.opacity ?? 1)
                    v = cur.superview
                }
                if !hidden && alpha > 0.01 { seen += 1 }
            }
        }
        let responder = window?.firstResponder.map { "\(type(of: $0))" } ?? ""
        // The text of the field that has the keyboard (a field editor holds the find bar's text).
        let typing = String(((window?.firstResponder as? NSTextView)?.string ?? "").prefix(40))
            .replacingOccurrences(of: "\n", with: " ")
        let draft = (model.keptConversationProductID ?? pid).map { model.draftText(slot: model.draftSlot(for: $0)).count } ?? 0
        return "where: \(model.route) chat \(chat?.uuidString ?? "-") drawn \(drawn.map { "\($0)" } ?? "-") "
             + "thread views visible \(seen) of \(total); find open \(model.findBarOpen); find at \(model.findPosition.isEmpty ? "-" : model.findPosition); search open \(model.searchPresented); "
             + "keyboard in the thread's composer \(responder.contains("MessageTextView")); "
             + "draft \(draft) chars; typing into “\(typing)”"
    }

    private func productNamed(_ name: String?, _ model: AppModel) -> Product? {
        if let name, let hit = model.products.products.first(where: { $0.name.localizedCaseInsensitiveContains(name) }) {
            return hit
        }
        if let id = model.route.productID ?? model.selectedProductID { return model.products.product(id: id) }
        note("probe: no product"); return nil
    }

    private static let longDictation = (1...15).map {
        "Рядок \($0) надиктованого тексту, достатньо довгий, щоб переноситися на наступний рядок у полі."
    }.joined(separator: "\n")
}

/// How long the main thread takes to answer. A thread of its own asks it every 16 ms and waits for
/// the answer: a click or a key waits exactly as long. (A timer on the main thread measured this
/// before, and macOS fires a quiet app's timers late: a trace of 24 Dec has the main thread idle
/// through a 90 ms "stall" the timer reported.)
nonisolated private final class Heartbeat: @unchecked Sendable {
    private static let points = OSLog(subsystem: "app.bulava", category: .pointsOfInterest)
    private let lock = NSLock()
    private var running = false
    private var worst: TimeInterval = 0
    private var hitches = 0
    private var stalled: TimeInterval = 0
    private var began = Date()
    private var worstEnded: TimeInterval = 0

    /// When the longest wait ended, in seconds from the start.
    var worstAt: TimeInterval { lock.lock(); defer { lock.unlock() }; return worstEnded }

    func start() {
        lock.lock(); running = true; began = Date(); lock.unlock()
        let thread = Thread { [self] in
            while true {
                lock.lock(); let go = running; lock.unlock()
                guard go else { return }
                let asked = DispatchTime.now().uptimeNanoseconds
                let answered = DispatchSemaphore(value: 0)
                DispatchQueue.main.async { answered.signal() }
                answered.wait()
                let wait = Double(DispatchTime.now().uptimeNanoseconds - asked) / 1e9
                lock.lock()
                if wait > worst { worst = wait; worstEnded = Date().timeIntervalSince(began) }
                if wait > 0.05 {
                    hitches += 1; stalled += wait
                    // In a trace (Points of Interest), where the wait ended.
                    os_signpost(.event, log: Self.points, name: "main thread waited", "%{public}d ms", Int(wait * 1000))
                }
                lock.unlock()
                Thread.sleep(forTimeInterval: 0.016)
            }
        }
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    func stop() -> TimeInterval { report().worst }

    func report() -> (worst: TimeInterval, hitches: Int, stalled: TimeInterval) {
        lock.lock(); defer { lock.unlock() }
        running = false
        return (worst, hitches, stalled)
    }
}
