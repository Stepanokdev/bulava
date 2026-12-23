import SwiftUI
import AppKit
import UniformTypeIdentifiers

struct ConversationView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.surfaceShown) private var surfaceShown
    let productID: UUID

    // Geometry and lazy-row appearance can be reported from inside AppKit's layout pass.
    // Do not invalidate that same layout by scrolling or changing the visible rows from it.
    @State private var layoutActions = DeferredConversationLayoutActions()
    @State private var dropTargeted = false

    /// Whether the thread is still following its own tail.
    ///
    /// Following must not fight someone who scrolled up to read. While they are back in the
    /// history nothing moves under them; the moment they return to the bottom, the thread starts
    /// following again — and their own message always brings them back. See `TailFollow` for why
    /// this tracks "did they scroll away" rather than "are they at the bottom".
    @State private var follow = TailFollow()
    /// Whether the scroll under way is his own — see `TailFollow.advance(from:to:byHand:)`.
    @State private var scrollingByHand = false
    // Non-observed scroll bookkeeping; reading geometry never invalidates a layout.
    @State private var built = ThreadScrollWork()
    @State private var scrollBoundary = ConversationScrollBoundary()

    /// Find in this conversation. It belongs to the view and not to the model on purpose: it owns
    /// scrolling and focus, and it has to die with the thread it was searching.
    @State private var find = FindSession()
    @State private var findShown = false
    @FocusState private var findFocused: Bool

    /// A bounded, measured slice of the chat. Keeping at most three pages alive avoids both
    /// LazyVStack's inaccurate estimated heights and an eager layout of thousands of messages.
    @State private var window = TailWindow()
    static let pageSize = 30

    private var product: Product? { model.products.product(id: productID) }

    private var chatID: UUID? { model.conversations.displayedChatID(for: productID) }
    /// An archived chat opened from Archives or search: shown for reading, never written to.
    private var archived: Chat? { model.conversations.viewedArchivedChat(for: productID) }
    private var entries: [ConversationEntry] {
        guard let chatID else { return [] }
        return model.visibleEntries(inChat: chatID)
    }
    private var phase: DirectChatPhase { model.directPhase(for: chatID) }
    private var activity: NowLine? { model.directActivity(for: chatID) }
    private var queueCount: Int { model.directQueueCount(for: chatID) }
    private var isFresh: Bool { entries.isEmpty }
    /// The part of the chat the thread holds: from the entry it starts at to the end.
    private var shownEntries: ArraySlice<ConversationEntry> { window.shown(of: entries, in: chatID) }
    private var hiddenCount: Int { shownEntries.startIndex }
    private var hiddenAfter: Int { entries.count - shownEntries.endIndex }

    var body: some View {
        let displayedChat = chatID
        ScrollViewReader { proxy in
            ZStack {
                ScrollView {
                    // Every row in this bounded window is measured. In a lazy stack, a correction
                    // of an estimated row's height could leave the viewport past its content or
                    // in a gap, particularly while another answer was streaming.
                    VStack(alignment: .leading, spacing: 0) {
                        if isFresh {
                            invitation
                        } else {
                            feed(proxy)
                        }

                        if hiddenAfter == 0 {
                            if !entries.contains(where: { $0.kind == .question }) {
                                SessionStatusRow(phase: phase, activity: activity, queueCount: queueCount,
                                                 degradation: model.directDegradation(for: chatID),
                                                 run: chatID.flatMap { model.chatRuns[$0] })
                                    .padding(.top, 12)
                            }
                            UncheckedFoldersRow(chatID: chatID)
                            ChatOutcomeActions(chatID: chatID)
                        } else if let chat = displayedChat, let last = shownEntries.last?.id {
                            HistoryPageRow(hidden: hiddenAfter, earlier: false) {
                                showPage(.later, proxy, chat: chat, keep: last)
                            }
                            Button("Jump to latest") { jumpToLatest(proxy) }
                                .buttonStyle(.borderless)
                                .font(Typo.caption)
                                .frame(maxWidth: .infinity)
                        }

                        // This is a real one-point native row (not a zero-sized background).
                        // SwiftUI is free to omit the latter, leaving no AppKit view to configure.
                        ConversationScrollBounds(boundary: scrollBoundary, chat: displayedChat)
                            .frame(height: 1)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                            .id(Self.bottomAnchor)
                    }
                    .frame(maxWidth: Metrics.readingWidth, alignment: .leading)
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 30)
                    .padding(.top, 26)
                    .padding(.bottom, 24)
                    .environment(\.conversationScrollBoundary, scrollBoundary)
                    .environment(\.conversationBoundaryChat, displayedChat)
                }
                .id(displayedChat)
                .scrollIndicators(.automatic)
                .defaultScrollAnchor(.bottom, for: .initialOffset)
                .onScrollGeometryChange(for: TailFollow.Frame.self) { geometry in
                    TailFollow.Frame(offsetY: geometry.contentOffset.y,
                                     contentHeight: geometry.contentSize.height,
                                     viewportHeight: geometry.containerSize.height,
                                     viewportWidth: geometry.containerSize.width,
                                     topInset: geometry.contentInsets.top,
                                     bottomInset: geometry.contentInsets.bottom)
                } action: { old, new in
                    guard chatID == displayedChat else { return }
                    built.offset = new.offsetY
                    built.height = new.contentHeight
                    built.frame = new
                    // Do not drive a scroll while the layout callback is still on AppKit's stack.
                    afterLayout {
                        scrollBoundary.enforce()
                        guard built.ready, !built.paging, surfaceShown else { return }
                        let stableViewport = abs(new.viewportWidth - old.viewportWidth) <= 0.5
                            && abs(new.viewportHeight - old.viewportHeight) <= 0.5
                            && abs(new.topInset - old.topInset) <= 0.5
                            && abs(new.bottomInset - old.bottomInset) <= 0.5
                        let movement: HistoryViewportEdges.Motion
                        if stableViewport, new.contentHeight >= old.contentHeight - 0.5 {
                            if new.offsetY < old.offsetY - TailFollow.deadband { movement = .earlier }
                            else if new.offsetY > old.offsetY + TailFollow.deadband { movement = .later }
                            else { movement = .none }
                        } else { movement = .none }
                        if requestHistoryPage(proxy, chat: displayedChat, motion: movement,
                                              liveGesture: stableViewport && scrollingByHand) { return }
                        // The bottom of an older page isn't the end of the conversation.
                        if hiddenAfter == 0 {
                            var next = follow
                            let keepUp = next.advance(from: old, to: new, byHand: scrollingByHand)
                            if next != follow { follow = next }
                            if keepUp, new.distanceFromBottom > 0.5 {
                                scrollToBottom(proxy)
                            }
                        }
                    }
                }
                // A hand on the trackpad is the one thing that takes the thread back from a find
                // jump. A programmatic scroll reports `.animating`, so this cannot mistake Find's
                // own jump for the reader changing their mind.
                .onScrollPhaseChange { _, phase in
                    // A fling keeps moving after the fingers lift, and it is still his.
                    guard chatID == displayedChat else { return }
                    let byHand = phase == .interacting || phase == .tracking || phase == .decelerating
                    let takesControl = phase == .interacting || phase == .tracking
                    afterLayout {
                        let oldHand = scrollingByHand
                        if byHand != scrollingByHand { scrollingByHand = byHand }
                        if takesControl, follow.pinned {
                            follow.unpin()
                            built.findScrollTask?.cancel()
                        }
                        if requestHistoryPage(proxy, chat: displayedChat, motion: .none, liveGesture: byHand) { return }
                        if !byHand, follow.following, oldHand, hiddenAfter == 0 {
                            scrollToBottom(proxy)
                        }
                    }
                }

                .safeAreaInset(edge: .top, spacing: 0) {
                    VStack(spacing: 0) {
                        WorkCopyBar(chatID: chatID)
                        findLayer(proxy)
                    }
                }

                .safeAreaInset(edge: .bottom, spacing: 0) {
                    if let archived {
                        ArchivedChatBar(chat: archived)
                    } else {
                        Composer(productID: productID)
                    }
                }

                if dropTargeted { fileDropOverlay }
            }
            // Not `dropDestination(for: URL.self)`: a dragged screenshot thumbnail carries no file
            // URL at all — the shot is still a promise on its way to the desktop — so that reading
            // saw an empty drop and refused it. Taking the item providers instead lets the PNG the
            // thumbnail really is carrying through.
            .onDrop(of: [.fileURL, .image], isTargeted: Binding(
                get: { dropTargeted },
                // An archived chat takes nothing: the files would wait in the live chat's draft,
                // out of sight, and the overlay would promise a message that cannot be sent.
                set: { dropTargeted = $0 && archived == nil })) { providers in
                guard archived == nil else { return false }
                return model.importDrop(providers, into: productID)
            }
            .animation(Motion.hover, value: dropTargeted)
            .environment(\.findMark, findMark)
            .environment(\.chatReadOnly, archived != nil)
            .task(id: chatID) {
                layoutActions.cancelAll()
                scrollingByHand = false
                // The page it opened on, held by its first entry from now on.
                window = TailWindow.latest(of: entries, in: chatID)
                built.reset()
                watchNativePageEdges(proxy, chat: displayedChat)
                closeFind(focusComposer: false)
                follow.rejoin()
                model.syncDirectChats()
                scrollToBottom(proxy)
                try? await _Concurrency.Task.sleep(for: .milliseconds(350))
                // The catch-up scroll belongs to the chat that asked for it. Without this guard
                // it fires for a chat already left behind — and lands on a find jump the reader
                // has just made in the new one.
                guard !_Concurrency.Task.isCancelled, chatID == displayedChat else { return }
                built.ready = true
                scrollBoundary.enforce()
                scrollToBottom(proxy)
            }

            // The run's steps, from the engine's journal, for the line under the chat.
            .task(id: chatID) { await model.watchChatRun(chatID: chatID) }

            // ⌘F, ⌘G and ⇧⌘G come from the menu bar, which cannot see this view's state.
            .onChange(of: model.findOpenRequest) { _, _ in if surfaceShown { openFind() } }
            .onChange(of: model.findNextRequest) { _, _ in if surfaceShown { step(1, proxy) } }
            .onChange(of: model.findPreviousRequest) { _, _ in if surfaceShown { step(-1, proxy) } }

            .onChange(of: find.query) { _, _ in
                refreshFind()
                if let place = find.active { go(to: place, proxy) }
            }
            // An answer still being written grows the results under the reader. The cursor is
            // held by identity, so it stays on the very result they are standing on.
            .onChange(of: tailSignature) { _, _ in refreshFind() }
            // An explanation finishing adds words to a turn that is otherwise standing still,
            // so the counter has to be told about it the same way. Watching the assembled prose
            // rather than the store's count also catches "Explain again", which replaces one in
            // place; while nobody is searching it is empty and this costs nothing.
            .onChange(of: explainedProse) { _, _ in refreshFind() }

            .onChange(of: findShown) { _, shown in model.findBarOpen = shown }
            // Hidden under a section, the conversation lets go of what its leaving used to end: a
            // find bar open there would keep the keyboard and the menu's Find Next for a thread
            // nobody can see (20 Dec, review of the kept conversation).
            .onChange(of: surfaceShown) { _, shown in
                guard !shown else {
                    watchNativePageEdges(proxy, chat: displayedChat)
                    return
                }
                scrollBoundary.stopWatchingBounds()
                closeFind(focusComposer: false)
                built.cancelPage()
                layoutActions.cancelAll()
                model.findBarOpen = false
            }
            .onDisappear {
                scrollBoundary.stopWatchingBounds()
                model.findBarOpen = false
                layoutActions.cancelAll()
                built.reset()
            }

            // A working agent does not add entries — it grows the last one, and the status line
            // under it changes as it goes. Watching only the COUNT meant the thread sat still
            // while text streamed in below the fold, and every answer had to be scrolled to by
            // hand.
            .onChange(of: entries.last?.id) { _, _ in
                // Only a new outgoing message should take a reader out of history, not a change
                // to the status line while an existing user message happens to be last.
                guard entries.last?.kind == .user else { return }
                if hiddenAfter > 0 { jumpToLatest(proxy) }
                else {
                    built.cancelPage()
                    built.findScrollTask?.cancel()
                    follow.rejoin()
                    scrollToBottom(proxy)
                }
            }
            .onChange(of: tailSignature) { _, _ in
                // Streaming chunks never start overlapping scroll animations.
                guard follow.following, !built.paging else { return }
                if hiddenAfter > 0 { jumpToLatest(proxy) }
                else { scrollToBottom(proxy) }
            }
        }
    }

    /// Everything that can change the height of the thread without adding an entry: the last
    /// entry's own growth, the activity line, the queue, the phase.
    private var tailSignature: String {
        var parts = ["\(entries.count)"]
        if let last = entries.last {
            parts.append("\(last.id):\(last.text.count):\(last.blocks.count):\(last.attachments.count)")
        }
        parts.append(activity?.key ?? "")
        parts.append(activity?.object ?? "")
        parts.append(activity?.detail ?? "")
        parts.append("\(phase)")
        parts.append("\(queueCount)")
        return parts.joined(separator: "|")
    }

    private var fileDropOverlay: some View {
        ZStack {
            Palette.content.opacity(0.72)
                .background(.ultraThinMaterial)
            RoundedRectangle(cornerRadius: Metrics.radiusModal, style: .continuous)
                .strokeBorder(Palette.accent, style: StrokeStyle(lineWidth: 2, dash: [7, 5]))
                .padding(18)
            VStack(spacing: 9) {
                Image(systemName: "doc.badge.plus")
                    .font(.system(size: 24, weight: .medium))
                    .foregroundStyle(Palette.accentEmphasis)
                Text("Drop files to attach them")
                    .font(Typo.cardTitle)
                    .foregroundStyle(Palette.text)
                Text("They will be added to this message")
                    .font(Typo.caption)
                    .foregroundStyle(Palette.textSecondary)
            }
        }
        .allowsHitTesting(false)
        .transition(.opacity)
    }

    // MARK: - Find in this conversation

    /// The bar sits in the thread's top safe area, so a result scrolled to lands below it instead
    /// of behind it. The gradient is the same trick the composer plays at the other end: the
    /// inset reserves the room, and the thread still passes under it as it scrolls.
    @ViewBuilder private func findLayer(_ proxy: ScrollViewProxy) -> some View {
        if findShown {
            FindBar(session: $find,
                    focused: $findFocused,
                    onStep: { delta in step(delta, proxy) },
                    onClose: { closeFind(focusComposer: true) })
                // Right-hand end of the reading column — the same edge the composer ends on, and
                // out of the way of the prose, which is set left.
                .frame(maxWidth: .infinity, alignment: .trailing)
                .padding(.horizontal, 30)
                .padding(.top, 12)
                .padding(.bottom, 10)
                .frame(maxWidth: Metrics.readingWidth + 60)
                .frame(maxWidth: .infinity)
                .background(
                    LinearGradient(colors: [Palette.content, Palette.content.opacity(0)],
                                   startPoint: .top, endPoint: .bottom)
                        .allowsHitTesting(false)
                )
                .transition(.move(edge: .top).combined(with: .opacity))
        }
    }

    private var findMark: FindMark {
        guard findShown, let active = find.active else { return FindMark() }
        var mark = FindMark(query: find.query,
                            activeEntryID: active.entryID,
                            activeBlockID: active.blockID)
        if case .range(let occurrence) = active.mark { mark.activeOccurrence = occurrence }
        return mark
    }

    private func openFind() {
        withAnimation(Motion.arrive) { findShown = true }
        refreshFind()
        // ⌘F pressed a second time, with the bar already up and the caret back in the composer:
        // setting a focus flag that is already true changes nothing, so it is put down and taken
        // up again on the next turn of the loop.
        findFocused = false
        _Concurrency.Task { @MainActor in if surfaceShown { findFocused = true } }
    }

    private func closeFind(focusComposer: Bool) {
        guard findShown || !find.query.isEmpty else { return }
        withAnimation(Motion.arrive) { findShown = false }
        find.clear()
        findFocused = false
        follow.unpin()
        built.findScrollTask?.cancel()
        if focusComposer { model.composerFocusRequest = UUID() }
    }

    private func refreshFind() {
        guard findShown, !find.query.isEmpty else {
            if !find.isEmpty { find.refresh([]) }
            // Nothing to stand on any more, so the thread goes back to following its own tail.
            // Without this, deleting the phrase left a live answer pinned and apparently frozen.
            if find.query.isEmpty { follow.unpin() }
            return
        }
        find.refresh(ConversationFind.places(in: entries, query: find.query,
                                             explained: explainedProse))
    }

    /// What each turn's explanation panel is showing, for the index to walk with everything else
    /// on the page. Empty while nobody is searching — rendering every stored explanation to plain
    /// text costs more than the thread itself, and nothing needs it until a phrase is typed.
    private var explainedProse: [UUID: String] {
        guard findShown, !find.query.isEmpty else { return [:] }
        var out: [UUID: String] = [:]
        // Straight from the store: Find needs the words of the explanations there are, and the
        // full state — which fingerprints each turn's whole content to tell whether it went stale
        // — asked for every answer of a long thread on every streamed chunk held the window still.
        for entry in entries where entry.kind == .foreman {
            let brief = model.explanations.explanation(.turn(entry.id), .brief)?.text
            let steps = model.explanations.explanation(.turn(entry.id), .stepByStep)?.text
            guard brief != nil || steps != nil else { continue }
            let text = ConversationFind.explainedText(brief: brief, stepByStep: steps)
            if !text.isEmpty { out[entry.id] = text }
        }
        return out
    }

    private func go(to place: FindPlace, _ proxy: ScrollViewProxy) {
        // Pinned BEFORE the scroll: a result within the last forty points of the thread is inside
        // the tail-follow slack, and without the pin the next chunk of a streaming answer would
        // drag the reader straight back down off it.
        follow.pin()
        // Find places the result in a measured page, then aims at its exact anchor after the
        // page has committed; it no longer guesses the heights of unbuilt rows.
        built.cancelPage()
        // A single scroll mechanism (the reader proxy) owns the scroll position, so no bound
        // edge can be re-applied by SwiftUI while Find is holding its own place.
        let target = place.scrollID
        let wanted = place.entryID
        let chat = chatID
        showFrom(wanted)
        built.findScrollTask?.cancel()
        built.findScrollTask = _Concurrency.Task { @MainActor in
            // The window may have gained rows for the target. Let that layout commit first.
            try? await _Concurrency.Task.sleep(for: .milliseconds(40))
            guard !_Concurrency.Task.isCancelled, chatID == chat,
                  follow.pinned, find.active?.scrollID == target else { return }
            proxy.scrollTo(wanted, anchor: .top)
            // The row is measured; let TextKit's inner Find anchor settle, too.
            var still = 0
            var last = built.offset
            for _ in 0..<40 {
                try? await _Concurrency.Task.sleep(for: .milliseconds(50))
                guard !_Concurrency.Task.isCancelled, chatID == chat,
                      follow.pinned, find.active?.scrollID == target else { return }
                proxy.scrollTo(target, anchor: .top)
                try? await _Concurrency.Task.sleep(for: .milliseconds(30))
                guard !_Concurrency.Task.isCancelled, chatID == chat,
                      follow.pinned, find.active?.scrollID == target else { return }
                still = abs(built.offset - last) < 1 && abs(built.height - built.lastHeight) < 1 ? still + 1 : 0
                last = built.offset
                built.lastHeight = built.height
                if still >= 3 { return }
            }
        }
    }

    private func step(_ delta: Int, _ proxy: ScrollViewProxy) {
        guard findShown else { return }
        if let place = find.step(delta) { go(to: place, proxy) }
    }

    private static let bottomAnchor = "conversation.bottom"
    private enum PageDirection { case earlier, later }

    /// AppKit's bounds notifications also fire when an NSClipView reaches its native inset-
    /// adjusted end without another SwiftUI geometry change. Always defer any page mutation.
    private func watchNativePageEdges(_ proxy: ScrollViewProxy, chat: UUID?) {
        guard surfaceShown, let chat else {
            scrollBoundary.stopWatchingBounds()
            return
        }
        scrollBoundary.watchBounds(chat: chat) { motion in
            guard self.chatID == chat else { return }
            afterLayout {
                _ = requestHistoryPage(proxy, chat: chat, motion: motion, liveGesture: false)
            }
        }
    }

    @discardableResult
    private func requestHistoryPage(_ proxy: ScrollViewProxy, chat: UUID?,
                                    motion: HistoryViewportEdges.Motion, liveGesture: Bool) -> Bool {
        guard surfaceShown, built.ready, !built.paging, !follow.pinned,
              let chat, self.chatID == chat else { return false }
        // Native coordinates are the authority for pagination. Safe-area insets in SwiftUI's
        // scroll geometry can be accounted for differently than AppKit's actual visible rect.
        let native = scrollBoundary.historyEdges
        let top = native?.top ?? built.frame?.distanceFromTop ?? .infinity
        let bottom = native?.bottom ?? built.frame?.distanceFromBottom ?? .infinity
        let scrollable = native?.scrollable ?? built.frame.map { $0.contentHeight > $0.viewportHeight } ?? false
        if hiddenCount > 0, top <= 20, scrollable,
           (motion == .earlier || (motion == .none && liveGesture)), let first = shownEntries.first?.id {
            follow.leaveForHistory()
            showPage(.earlier, proxy, chat: chat, keep: first)
            return true
        }
        if hiddenAfter > 0, bottom <= 20, (motion == .later || (motion == .none && liveGesture)),
           let last = shownEntries.last?.id {
            showPage(.later, proxy, chat: chat, keep: last)
            return true
        }
        return false
    }

    /// Replace a page outside the current layout callback and keep its shared boundary row.
    /// A measured stack needs no estimates or emergency rebuild. Suppress follow and subsequent
    /// requests until the anchor is restored, so a shrinking page cannot pull the reader to the tail.
    private func showPage(_ direction: PageDirection, _ proxy: ScrollViewProxy,
                          chat: UUID, keep: UUID) {
        guard chatID == chat else { return }
        afterLayout(key: .earlierPage) {
            guard built.ready, !built.paging, self.chatID == chat,
                  surfaceShown else { return }
            let next: TailWindow?
            switch direction {
            case .earlier:
                guard shownEntries.first?.id == keep else { return }
                next = window.earlier(of: entries, in: chat)
            case .later:
                guard shownEntries.last?.id == keep else { return }
                next = window.later(of: entries, in: chat)
            }
            guard let next else { return }
            built.findScrollTask?.cancel()
            follow.leaveForHistory()
            built.paging = true
            var transaction = Transaction(animation: nil)
            transaction.disablesAnimations = true
            withTransaction(transaction) { window = next }
            // The non-Sendable SwiftUI proxy remains on the main actor while the page commits.
            let anchor = PageScrollAnchor(proxy: proxy, entryID: keep,
                                          edge: direction == .earlier ? .top : .bottom)
            built.pageScrollTask = _Concurrency.Task { @MainActor in
                defer {
                    if !_Concurrency.Task.isCancelled { built.paging = false }
                }
                try? await _Concurrency.Task.sleep(for: .milliseconds(35))
                guard !_Concurrency.Task.isCancelled, self.chatID == chat, window == next else { return }
                anchor.restore()
                // Allow geometry to settle before another boundary request is acted on.
                try? await _Concurrency.Task.sleep(for: .milliseconds(150))
            }
        }
    }

    private func jumpToLatest(_ proxy: ScrollViewProxy) {
        built.cancelPage()
        built.findScrollTask?.cancel()
        follow.rejoin()
        let latest = TailWindow.latest(of: entries, in: chatID)
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) { window = latest }
        let chat = chatID
        built.paging = true
        built.pageScrollTask = _Concurrency.Task { @MainActor in
            try? await _Concurrency.Task.sleep(for: .milliseconds(35))
            guard !_Concurrency.Task.isCancelled, chatID == chat, window == latest else { return }
            built.paging = false
            scrollToBottom(proxy)
        }
    }

    /// Everything from `entryID` to the end in the thread, so Find can land on it.
    private func showFrom(_ entryID: UUID) {
        guard let chatID else { return }
        window = window.reaching(entryID, of: entries, in: chatID)
    }

    private func afterLayout(key: DeferredConversationLayoutActions.Key? = nil,
                             _ action: @escaping @MainActor () -> Void) {
        let chat = chatID
        layoutActions.enqueue(key: key) {
            guard chatID == chat else { return }
            action()
        }
    }

    private func scrollToBottom(_ proxy: ScrollViewProxy) {
        // One mechanism and one deferred request, never inside a layout callback. No animation
        // on streamed chunks: overlapping animations could keep moving after a reader scrolls.
        afterLayout(key: .bottom) {
            guard follow.following, !follow.pinned, !scrollingByHand,
                  !built.paging, hiddenAfter == 0, surfaceShown else { return }
            var transaction = Transaction(animation: nil)
            transaction.disablesAnimations = true
            withTransaction(transaction) { proxy.scrollTo(Self.bottomAnchor, anchor: .bottom) }
        }
    }

    // MARK: - Invitation

    private var invitation: some View {
        InviteState(
            systemImage: "moon.stars",
            title: Text("Start a Night Shift conversation"),
            message: "Write exactly as you would in the terminal. Follow-up messages stay in this chat, and you can resume it later.")
        .padding(.vertical, 60)
    }

    // MARK: - Feed

    @ViewBuilder private func feed(_ proxy: ScrollViewProxy) -> some View {
        if hiddenCount > 0, let chat = chatID, let first = shownEntries.first?.id {
            HistoryPageRow(hidden: hiddenCount, earlier: true) { showPage(.earlier, proxy, chat: chat, keep: first) }
                .padding(.bottom, 22)
        }
        ForEach(shownEntries) { entry in
            EntryView(entry: entry, productID: productID)
                .padding(.bottom, 22)
                .background(alignment: .top) {
                    Color.clear.frame(height: 1).findAnchor(entry: entry.id)
                }
                .id(entry.id)
        }
    }

}

/// Under the last answer, when the check after it did not look at the folder the work was done in.
///
/// The check runs in the chat's folder only. A chat left in the product's default folder whose agent
/// worked next door ends with nothing checked there and the changed repository never checked at all;
/// the review knew, and the screen said nothing. This says it, names the folder, and offers to check
/// it — or to move the chat there, so the next answer is checked where the work is.
private struct UncheckedFoldersRow: View {
    @Environment(AppModel.self) private var model
    let chatID: UUID?

    @State private var report: UncheckedFolders?
    @State private var pendingMove: UncheckedFolders.Folder?

    private var phaseActive: Bool { model.directPhase(for: chatID).isActive }
    private var chat: Chat? { chatID.flatMap { model.conversations.chat(id: $0) } }
    /// Read again when the turn ends, when something new is said, and when a check from here ends.
    private var refreshKey: String {
        let last = chatID.flatMap { model.conversations.entries(inChat: $0).last?.id.uuidString } ?? "-"
        return "\(chatID?.uuidString ?? "-")|\(phaseActive)|\(last)|\(model.elsewhereRevision)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Never empty. A view with nothing in it never appears in the thread's lazy stack, so a
            // task hung on it never runs — and the report it would load is the only thing that could
            // make it non-empty. The first version of this row showed nothing, ever, for that reason.
            Color.clear.frame(height: 0)
            if let report, report.needsAttention, !phaseActive, let chatID {
                VStack(alignment: .leading, spacing: 10) {
                    let unchecked = report.folders.filter { $0.result == nil }
                    if !unchecked.isEmpty {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: "exclamationmark.circle")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(Palette.orange)
                                .padding(.top, 1)
                            Text(verbatim: headline(report, unchecked: unchecked))
                                .font(Typo.caption)
                                .foregroundStyle(Palette.textSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    ForEach(report.folders.filter { !$0.isSettled }) { folder in
                        folderRow(folder, report: report, chatID: chatID)
                    }
                }
                .padding(.top, 14)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: refreshKey) { report = await model.uncheckedFolders(chatID: chatID) }
        .confirmationDialog(Text(String(format: String(localized: "Move this chat to “%@”?"),
                                        pendingMove?.name ?? "")),
                            isPresented: Binding(get: { pendingMove != nil },
                                                 set: { if !$0 { pendingMove = nil } }),
                            titleVisibility: .visible, presenting: pendingMove) { folder in
            Button { move(to: folder) } label: { Text("Move") }
            Button(role: .cancel) { pendingMove = nil } label: { Text("Cancel") }
        } message: { folder in
            Text(String(format: String(localized: "The conversation stays here. The agent starts a new session in “%@” and gets the last messages of this chat. Its session in “%@” ends, along with anything it left running there."),
                        folder.name, report?.primaryName ?? ""))
        }
    }

    private func headline(_ report: UncheckedFolders, unchecked: [UncheckedFolders.Folder]) -> String {
        let names = unchecked.map(\.name).joined(separator: ", ")
        return report.primaryUntouched
            ? String(format: String(localized: "No checks ran: nothing changed in “%@”. The changes are in %@ and were not checked."),
                     report.primaryName, names)
            : String(format: String(localized: "The changes in %@ were not checked: the check after an answer runs only in “%@”."),
                     names, report.primaryName)
    }

    @ViewBuilder
    private func folderRow(_ folder: UncheckedFolders.Folder, report: UncheckedFolders,
                           chatID: UUID) -> some View {
        if model.checkingElsewhere[chatID]?.contains(folder.path) == true {
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
                Text(verbatim: String(format: String(localized: "Checking “%@”…"), folder.name))
                    .font(Typo.caption)
                    .foregroundStyle(Palette.textTertiary)
            }
        } else {
            VStack(alignment: .leading, spacing: 6) {
                if let result = folder.result {
                    Text(verbatim: result.sentence(folder: folder.name))
                        .font(Typo.caption)
                        .foregroundStyle(result.verdict == .failed ? Palette.orange : Palette.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                WrappingHStack(horizontalSpacing: 8, verticalSpacing: 8) {
                    if let log = folder.result?.log {
                        Button("Open log") { model.openCheckLog(log) }
                            .buttonStyle(.bulava(.secondary))
                    }
                    // Only while the run whose answer this is still holds its folder: a stopped run
                    // has nothing left to check from, and a press would only report that.
                    if report.canCheck {
                        Button {
                            check(folder, runID: report.runID, chatID: chatID)
                        } label: {
                            Text(verbatim: folder.result == nil
                                 ? String(format: String(localized: "Check “%@”"), folder.name)
                                 : String(localized: "Check again"))
                        }
                        .buttonStyle(.bulava(folder.result == nil ? .primary : .secondary))
                    }
                    // Moving is for a folder of the product's, in a chat that may move now.
                    if folder.projectID != nil, model.chatFolderLock(chatID: chatID) == nil {
                        Button {
                            pendingMove = folder
                        } label: {
                            Text(verbatim: String(format: String(localized: "Move the chat to “%@”"), folder.name))
                        }
                        .buttonStyle(.bulava(.secondary))
                        .help(Text("The next answer is then checked in that folder"))
                    }
                }
            }
        }
    }

    private func check(_ folder: UncheckedFolders.Folder, runID: String?, chatID: UUID) {
        Task { await model.checkElsewhere(chatID: chatID, folder: folder, runID: runID) }
    }

    private func move(to folder: UncheckedFolders.Folder) {
        pendingMove = nil
        guard let projectID = folder.projectID, let chat else { return }
        let chatID = chat.id, productID = chat.productID
        Task {
            if let problem = await model.chooseChatFolder(projectID, productID: productID, chatID: chatID) {
                model.toast = ToastMessage(text: problem, kind: .error)
            }
        }
    }
}

/// Under the last answer, once a turn has ended: everything to do about the result — merge or discard
/// a run's changes, mark it done or reviewed, make a report, open one. These used to live only in the
/// inspector (a 5-pt dot) or the top copy bar, so a finished chat looked like it offered nothing. The
/// list is decided by `AppModel.chatOutcomeActions` (tested there); this draws it. Shown whether or
/// not the chat ever asked a question — the status row above hides itself once it has.
private struct ChatOutcomeActions: View {
    @Environment(AppModel.self) private var model
    let chatID: UUID?
    @State private var working = false
    @State private var confirmingDiscard = false
    @State private var problem: String?

    private var chat: Chat? { chatID.flatMap { model.conversations.chat(id: $0) } }
    private var run: AutomationRun? { chat?.automationRunID.flatMap { model.automations.run(id: $0) } }
    private var copyIsLive: Bool { run?.workspaceID.flatMap { model.automations.copy(id: $0)?.isLive } ?? false }

    var body: some View {
        let actions = model.chatOutcomeActions(forChat: chatID)
        if let chatID, !actions.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                WrappingHStack(horizontalSpacing: 8, verticalSpacing: 8) {
                    ForEach(Array(actions.enumerated()), id: \.offset) { _, action in
                        button(for: action, chatID: chatID)
                    }
                }
                .disabled(working)
                if let problem {
                    Text(verbatim: problem)
                        .font(Typo.caption)
                        .foregroundStyle(Palette.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.top, 14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .confirmationDialog(Text("Throw these changes away?"), isPresented: $confirmingDiscard,
                                titleVisibility: .visible) {
                Button("Discard changes", role: .destructive) { discard(chatID) }
                Button("Keep", role: .cancel) {}
            } message: {
                Text(copyIsLive
                     ? "The changes and their branch are deleted. Your folder is not touched."
                     : "The run is marked thrown away, and its branch is removed if it is still in your repo. Your folder is not touched.")
            }
        }
    }

    @ViewBuilder private func button(for action: AppModel.OutcomeAction, chatID: UUID) -> some View {
        switch action {
        case .merge(let into):
            Button(String(format: String(localized: "Merge into %@"), into)) { performMerge(chatID) }
                .buttonStyle(.bulava(.primary))
        case .markDone:
            Button("Done") { markDone() }
                .buttonStyle(.bulava(.primary))
                .help(Text("You have already merged or dealt with this. Marks it done so the next run is no longer held back."))
        case .discard:
            Button("Discard changes") { confirmingDiscard = true }
                .buttonStyle(.bulava(.danger))
        case .markReviewed:
            Button("Mark reviewed") { if let run { model.markRunSeen(run.id) } }
                .buttonStyle(.bulava(.secondary))
        case .createReport:
            Button("Create report") { model.generateChatReport(chatID: chatID) }
                .buttonStyle(.bulava(.secondary))
        case .openReport(let path):
            Button("Open report") {
                let questions = DecisionSet.load(besides: URL(fileURLWithPath: path))
                model.openChatReport(chatID: chatID, path: path, title: questions?.title ?? chat?.title ?? "")
            }
            .buttonStyle(.bulava(.secondary))
        case .writingReport:
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
                Text("Writing the report…")
                    .font(Typo.caption)
                    .foregroundStyle(Palette.textTertiary)
            }
        }
    }

    private func performMerge(_ chatID: UUID) {
        working = true
        Task {
            problem = run != nil ? await model.mergeRun(run!.id) : await model.mergeChatCopy(chatID)
            working = false
        }
    }

    private func discard(_ chatID: UUID) {
        working = true
        Task {
            problem = run != nil ? await model.discardRun(run!.id) : await model.discardChatCopy(chatID)
            working = false
        }
    }

    private func markDone() {
        guard let run else { return }
        working = true
        Task {
            problem = await model.markRunHandled(run.id)
            working = false
        }
    }
}

private struct SessionStatusRow: View {
    let phase: DirectChatPhase
    let activity: NowLine?
    let queueCount: Int
    /// Working a hand short. The engine has always recorded this; until now nothing showed it, so
    /// a run continuing without Codex looked exactly like one that had both engineers on it.
    var degradation: String?
    /// The latest run of this chat, step by step, when the engine has journalled one.
    var run: ChatRun?

    /// "Work stopped" says THAT it stopped. When the engine said why — a review that needs a
    /// decision, a permission it was refused — the line says that instead of sending the reader
    /// up the thread to guess.
    private var label: String {
        if phase == .needsReview, case .waitingForYou(let why)? = run?.graph.overall,
           let why, !why.isEmpty {
            return String(format: String(localized: "Work stopped: %@"), RunNoteWording.interfaceText(why))
        }
        return phase.label
    }

    private var showsRun: Bool {
        guard let run, run.document != nil else { return false }
        if phase.isActive { return true }
        switch run.graph.overall {
        case .waitingForYou, .waitingForCodex, .waitingForLimit: return true
        default: return false
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 7) {
                if phase.isActive {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: phase.symbol)
                }
                // A refusal can be a page long — thirty repositories, each named (7 Dec). Under the
                // thread it is a line or four; the whole of it is in the notice that came with it,
                // with Copy, and here on hover. Unbounded, it outgrew its row while the lazy stack
                // still placed the row by its old height, and the text was drawn over the messages.
                Text(label)
                    .foregroundStyle(phase.isFailure ? Palette.red
                                     : phase.wantsAttention ? Palette.orange
                                     : Palette.textSecondary)
                    .lineLimit(4)
                    .truncationMode(.tail)
                    .fixedSize(horizontal: false, vertical: true)
                    .help(label)
                if phase == .auditing {
                    Text(verbatim: "AUDIT")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(Palette.accentEmphasis)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Palette.accentSoft))
                }
                Spacer(minLength: 0)
                if queueCount > 0 {
                    HStack(spacing: 4) {
                        Image(systemName: "clock.arrow.circlepath")
                        Text(String(localized: "Queued up"))
                        Text(verbatim: "\(queueCount)")
                    }
                    .foregroundStyle(Palette.textSecondary)
                }
            }
            if showsRun, let run {
                RunStrip(run: run)
                    .padding(.leading, 23)
            }
            if let activity, phase == .working {
                Text(activity.sentence)
                    .foregroundStyle(Palette.textFaint)
                    .lineLimit(2)
                    .padding(.leading, 23)
            }
            if let degradation, phase.isActive {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Image(systemName: "person.fill.questionmark")
                    Text(degradation)
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .foregroundStyle(Palette.textFaint)
                .padding(.leading, 23)
            }
        }
        .font(Typo.meta)
        .padding(.horizontal, phase.isActive || queueCount > 0 ? 10 : 0)
        .padding(.vertical, phase.isActive || queueCount > 0 ? 8 : 4)
        .background {
            if phase.isActive || queueCount > 0 {
                RoundedRectangle(cornerRadius: Metrics.radiusPanel, style: .continuous)
                    .fill(Palette.panel.opacity(0.75))
            }
        }
    }
}

// MARK: - An archived chat, read only

/// Takes the composer's place while an archived chat is open. The thread above stays readable;
/// the one way to write in it again is to bring it back first.
private struct ArchivedChatBar: View {
    @Environment(AppModel.self) private var model
    let chat: Chat

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "archivebox")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(Palette.textSecondary)
            VStack(alignment: .leading, spacing: 2) {
                Text("This chat is archived")
                    .font(Typo.body.weight(.semibold))
                    .foregroundStyle(Palette.text)
                Text("You can read it. Unarchive it to write here again.")
                    .font(Typo.caption)
                    .foregroundStyle(Palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Button { model.unarchiveChat(chat) } label: {
                Label { Text("Unarchive") } icon: { Image(systemName: "arrow.uturn.backward") }
                    .labelStyle(.titleAndIcon)
            }
            .buttonStyle(.bulava(.primary))
            .help(Text("Return this chat to the list and write in it again"))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(
            RoundedRectangle(cornerRadius: Metrics.radiusModal, style: .continuous)
                .fill(Palette.panel.opacity(0.92))
                .background(.ultraThinMaterial,
                            in: RoundedRectangle(cornerRadius: Metrics.radiusModal, style: .continuous))
        )
        .overlay(
            RoundedRectangle(cornerRadius: Metrics.radiusModal, style: .continuous)
                .strokeBorder(Palette.lineStrong, lineWidth: 1)
        )
        .floatingShadow()
        // The composer's own frame, so the thread above ends where it always does.
        .padding(.horizontal, 30)
        .padding(.top, 34)
        .padding(.bottom, 18)
        .frame(maxWidth: Metrics.readingWidth + 60)
        .frame(maxWidth: .infinity)
        .background(
            LinearGradient(colors: [Palette.content.opacity(0), Palette.content],
                           startPoint: .top, endPoint: .bottom)
                .allowsHitTesting(false)
        )
    }
}

private struct ChatReadOnlyKey: EnvironmentKey {
    static let defaultValue = false
}

private struct SurfaceShownKey: EnvironmentKey {
    static let defaultValue = true
}

extension EnvironmentValues {
    /// True inside an archived chat opened for reading. Controls that would write to the chat,
    /// answer for it or act on its work read this and stand down.
    var chatReadOnly: Bool {
        get { self[ChatReadOnlyKey.self] }
        set { self[ChatReadOnlyKey.self] = newValue }
    }

    /// False while the conversation is kept, hidden, under a section (ContentView's DetailSurface):
    /// what the menu bar sends a conversation — ⌘F, ⌘G — is not for one nobody can see.
    var surfaceShown: Bool {
        get { self[SurfaceShownKey.self] }
        set { self[SurfaceShownKey.self] = newValue }
    }
}

/// A measured window holds at most three pages. IDs keep the current page stable as the live
/// chat grows. Older windows have an explicit end, and can be traversed in both directions.
@MainActor
struct TailWindow: Equatable {
    var chatID: UUID?
    var firstID: UUID?
    var lastID: UUID?
    var pageSize = ConversationView.pageSize

    private var capacity: Int { max(1, pageSize) * 3 }

    static func latest(of entries: [ConversationEntry], in chatID: UUID?, pageSize: Int = ConversationView.pageSize) -> Self {
        Self(chatID: chatID, firstID: entries.suffix(pageSize).first?.id, pageSize: pageSize)
    }

    func shown(of entries: [ConversationEntry], in chatID: UUID?) -> ArraySlice<ConversationEntry> {
        guard self.chatID == chatID, let firstID,
              let start = entries.firstIndex(where: { $0.id == firstID }) else { return entries.suffix(pageSize) }
        let storedEnd = lastID.flatMap { id in entries.firstIndex(where: { $0.id == id }) }
            .map { $0 + 1 } ?? entries.endIndex
        let end = min(entries.endIndex, max(start + 1, storedEnd), start + capacity)
        return entries[start..<end]
    }

    private func window(_ range: Range<Int>, of entries: [ConversationEntry], in chatID: UUID?) -> Self {
        Self(chatID: chatID, firstID: entries[range.lowerBound].id,
             lastID: range.upperBound == entries.endIndex ? nil : entries[range.upperBound - 1].id,
             pageSize: pageSize)
    }

    func earlier(of entries: [ConversationEntry], in chatID: UUID?) -> Self? {
        let current = shown(of: entries, in: chatID)
        guard current.startIndex > entries.startIndex else { return nil }
        let start = max(entries.startIndex, current.startIndex - pageSize)
        let end = min(current.endIndex, start + capacity)
        return window(start..<end, of: entries, in: chatID)
    }

    func later(of entries: [ConversationEntry], in chatID: UUID?) -> Self? {
        let current = shown(of: entries, in: chatID)
        guard current.endIndex < entries.endIndex else { return nil }
        let end = min(entries.endIndex, current.endIndex + pageSize)
        let start = max(current.startIndex, end - capacity)
        return window(start..<end, of: entries, in: chatID)
    }

    func reaching(_ entryID: UUID, of entries: [ConversationEntry], in chatID: UUID?) -> Self {
        guard let index = entries.firstIndex(where: { $0.id == entryID }),
              !shown(of: entries, in: chatID).indices.contains(index) else { return self }
        let start = max(entries.startIndex, index - 5)
        let end = min(entries.endIndex, start + capacity)
        return window(start..<end, of: entries, in: chatID)
    }
}

private struct HistoryPageRow: View {
    let hidden: Int
    let earlier: Bool
    let load: () -> Void

    var body: some View {
        HStack {
            Spacer()
            Button(action: load) {
                if earlier {
                    Label("Show \(hidden) earlier messages", systemImage: "arrow.up")
                } else {
                    Label("Show \(hidden) newer messages", systemImage: "arrow.down")
                }
            }
            .buttonStyle(.borderless)
            .font(Typo.caption)
            .foregroundStyle(Palette.textSecondary)
            Spacer()
        }
        .padding(.vertical, 6)
    }
}

/// Explicitly shared by the conversation's document anchor and its native prose views.
/// The anchor is preferred; a prose view provides a fallback when SwiftUI delays attachment of
/// the document's last row. The scroll view is weak and never used from a layout callback.
@MainActor
final class ConversationScrollBoundary {
    // A recreated ScrollView may overlap the old document during SwiftUI's view replacement.
    // Register each native view under the chat that created it; an outgoing anchor must never
    // replace the new chat's anchor, even while both still have an NSWindow.
    private final class Candidates {
        weak var anchor: NSView?
        weak var prose: NSView?
    }
    private var candidates: [UUID: Candidates] = [:]
    private var activeChat: UUID?
    private weak var scroll: NSScrollView?
    private var scheduled = false
    private weak var observedClip: NSClipView?
    private var boundsObserver: NSObjectProtocol?
    private var boundsQueued = false
    private var boundsGeneration = 0
    private var onBoundsChanged: (@MainActor (HistoryViewportEdges.Motion) -> Void)?
    private var previousEdges: HistoryViewportEdges?

    var historyEdges: HistoryViewportEdges? {
        guard let scroll, let doc = scroll.documentView, doc.window != nil else { return nil }
        let clip = scroll.contentView
        return HistoryViewportEdges(document: doc.bounds, visible: clip.documentVisibleRect,
                                    topInset: clip.contentInsets.top, bottomInset: clip.contentInsets.bottom,
                                    flipped: doc.isFlipped)
    }

    func watchBounds(chat: UUID, _ action: @escaping @MainActor (HistoryViewportEdges.Motion) -> Void) {
        stopWatchingBounds()
        activeChat = chat
        // Registration can precede the task that switches chats. Keep the incoming candidates.
        candidates = candidates.filter { $0.key == chat }
        onBoundsChanged = action
        enforce()
    }

    func stopWatchingBounds() {
        clearBoundsObserver()
        activeChat = nil
        scroll = nil
        onBoundsChanged = nil
    }

    private func clearBoundsObserver() {
        boundsGeneration += 1
        boundsQueued = false
        if let boundsObserver { NotificationCenter.default.removeObserver(boundsObserver) }
        boundsObserver = nil
        observedClip = nil
        previousEdges = nil
    }

    private func observeBounds(of clip: NSClipView) {
        guard onBoundsChanged != nil, observedClip !== clip else { return }
        clearBoundsObserver()
        observedClip = clip
        previousEdges = historyEdges
        clip.postsBoundsChangedNotifications = true
        let generation = boundsGeneration
        boundsObserver = NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification,
                                                                object: clip, queue: .main) { [weak self] _ in
            // Do not run layout or mutate SwiftUI from the clip view's notification.
            DispatchQueue.main.async { [weak self] in
                guard let self, self.boundsGeneration == generation else { return }
                self.queueBoundsCheck()
            }
        }
    }

    private func queueBoundsCheck() {
        guard onBoundsChanged != nil, !boundsQueued else { return }
        boundsQueued = true
        let generation = boundsGeneration
        DispatchQueue.main.async { [weak self] in
            guard let self, self.boundsGeneration == generation else { return }
            self.boundsQueued = false
            guard let edges = self.historyEdges else { return }
            let motion = self.previousEdges.map { edges.motion(from: $0) } ?? .none
            self.previousEdges = edges
            if motion != .none { self.onBoundsChanged?(motion) }
        }
    }

    func attach(_ view: NSView, chat: UUID?, isAnchor: Bool = false) {
        // The old native view's didMoveToWindow(nil) is a detach, not a registration.
        guard let chat, view.window != nil else { return }
        let group = candidates[chat] ?? Candidates()
        if isAnchor { group.anchor = view } else { group.prose = view }
        candidates[chat] = group
        guard !scheduled else { return }
        scheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.scheduled = false
            self.enforce()
        }
    }

    private func enclosingScroll(for group: Candidates) -> NSScrollView? {
        // The document anchor is a direct child of this conversation's scroll document.
        // Its nearest enclosing scroll view is the exact target.
        if let anchor = group.anchor, anchor.window != nil, !anchor.isHiddenOrHasHiddenAncestor,
           let enclosing = anchor.enclosingScrollView, enclosing.documentView != nil {
            return enclosing
        }
        // Prose can sit inside another native scrolling component: walk outward in that case.
        guard let prose = group.prose, prose.window != nil, !prose.isHiddenOrHasHiddenAncestor else { return nil }
        var ancestor = prose.superview
        var enclosing: NSScrollView?
        while let view = ancestor {
            if let view = view as? NSScrollView, view.documentView != nil { enclosing = view }
            ancestor = view.superview
        }
        return enclosing
    }

    func enforce() {
        var incoming: NSScrollView?
        for (chat, group) in candidates {
            guard let enclosing = enclosingScroll(for: group) else { continue }
            // Configure attached native views even if their SwiftUI chat task hasn't started
            // yet. Only the selected chat is allowed to publish bounds or request pages.
            if enclosing.verticalScrollElasticity != .none { enclosing.verticalScrollElasticity = .none }
            if chat == activeChat { incoming = enclosing }
        }
        guard let incoming else {
            scroll = nil
            if observedClip != nil { clearBoundsObserver() }
            return
        }
        scroll = incoming
        observeBounds(of: incoming.contentView)
    }
}

private struct ConversationScrollBoundaryKey: EnvironmentKey {
    static let defaultValue: ConversationScrollBoundary? = nil
}

private struct ConversationBoundaryChatKey: EnvironmentKey {
    static let defaultValue: UUID? = nil
}

extension EnvironmentValues {
    var conversationBoundaryChat: UUID? {
        get { self[ConversationBoundaryChatKey.self] }
        set { self[ConversationBoundaryChatKey.self] = newValue }
    }

    var conversationScrollBoundary: ConversationScrollBoundary? {
        get { self[ConversationScrollBoundaryKey.self] }
        set { self[ConversationScrollBoundaryKey.self] = newValue }
    }
}

private struct ConversationScrollBounds: NSViewRepresentable {
    let boundary: ConversationScrollBoundary
    let chat: UUID?

    func makeNSView(context: Context) -> BoundaryView {
        let view = BoundaryView(frame: .zero)
        view.identifier = NSUserInterfaceItemIdentifier("conversation.scroll-boundary")
        view.boundary = boundary
        view.chat = chat
        return view
    }

    func updateNSView(_ nsView: BoundaryView, context: Context) {
        nsView.boundary = boundary
        nsView.chat = chat
        boundary.attach(nsView, chat: chat, isAnchor: true)
    }

    @MainActor
    final class BoundaryView: NSView {
        weak var boundary: ConversationScrollBoundary?
        var chat: UUID?

        // SwiftUI can reset native scroll configuration while installing the new document.
        // Schedule a recheck after the new anchor has actually participated in layout.
        override func layout() {
            super.layout()
            boundary?.attach(self, chat: chat, isAnchor: true)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            boundary?.attach(self, chat: chat, isAnchor: true)
        }

        override func viewDidMoveToSuperview() {
            super.viewDidMoveToSuperview()
            boundary?.attach(self, chat: chat, isAnchor: true)
        }
    }
}

/// The proxy belongs to the main actor; do not transfer it into the task's isolation region.
@MainActor
private final class PageScrollAnchor {
    private let proxy: ScrollViewProxy
    private let entryID: UUID
    private let edge: UnitPoint

    init(proxy: ScrollViewProxy, entryID: UUID, edge: UnitPoint) {
        self.proxy = proxy
        self.entryID = entryID
        self.edge = edge
    }

    func restore() {
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) { proxy.scrollTo(entryID, anchor: edge) }
    }
}

@MainActor
private final class ThreadScrollWork {
    var ready = false
    var paging = false
    var pageScrollTask: _Concurrency.Task<Void, Never>?
    var findScrollTask: _Concurrency.Task<Void, Never>?
    var frame: TailFollow.Frame?
    var offset: CGFloat = 0
    var height: CGFloat = 0
    var lastHeight: CGFloat = 0

    func cancelPage() {
        pageScrollTask?.cancel()
        pageScrollTask = nil
        paging = false
    }

    func reset() {
        cancelPage()
        findScrollTask?.cancel()
        findScrollTask = nil
        ready = false
        frame = nil
        offset = 0
        height = 0
        lastHeight = 0
    }
}
