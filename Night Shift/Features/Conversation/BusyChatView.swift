import SwiftUI

struct BusyChatView: View {
    @Environment(AppModel.self) private var model
    let productID: UUID

    var body: some View {
        let chatID = model.conversations.displayedChatID(for: productID)
        let archived = model.conversations.viewedArchivedChat(for: productID)
        VStack(spacing: 0) {
            BusyThread(items: chatID.map { model.busyChatItems(inChat: $0) } ?? [])
                .id(chatID)
                .environment(\.chatReadOnly, archived != nil)

            if let archived {
                archiveBar(archived)
            } else {
                Composer(productID: productID)
                    .overlay(alignment: .top) { status(for: chatID) }
            }
        }
        .chatFileDrop(productID: productID)
        .task(id: chatID) { model.syncDirectChats() }
        .task(id: chatID) { await model.watchChatRun(chatID: chatID) }
    }

    private func status(for chatID: UUID?) -> some View {
        let phase = model.directPhase(for: chatID)
        return HStack(spacing: 6) {
            Image(systemName: phase.symbol).accessibilityHidden(true)
            Text(phase.label)
                .lineLimit(1)
                .help(phase.label)
            if phase == .working, let chatID, let graph = model.chatRuns[chatID]?.graph,
               graph.isLive, let start = graph.startedAt {
                TimelineView(.periodic(from: .now, by: 60)) { context in
                    Text(verbatim: "· " + Fmt.elapsed(context.date.timeIntervalSince(start)))
                        .monospacedDigit()
                }
            }
        }
        .font(Typo.caption)
        .foregroundStyle(phase.isFailure ? Palette.red
                         : phase.wantsAttention ? Palette.orange : Palette.textSecondary)
        .frame(maxWidth: Metrics.readingWidth, alignment: .leading)
        .padding(.horizontal, 30)
        .frame(height: 34)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("busy.status")
    }

    private func archiveBar(_ chat: Chat) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "archivebox")
            VStack(alignment: .leading, spacing: 2) {
                Text("This chat is archived")
                    .font(Typo.body.weight(.semibold))
                    .foregroundStyle(Palette.text)
                Text("You can read it. Unarchive it to write here again.")
                    .font(Typo.caption)
            }
            Spacer(minLength: 8)
            Button { model.unarchiveChat(chat) } label: {
                Label("Unarchive", systemImage: "arrow.uturn.backward")
            }
            .buttonStyle(.bulava(.primary))
        }
        .foregroundStyle(Palette.textSecondary)
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(Palette.panel, in: RoundedRectangle(cornerRadius: Metrics.radiusModal))
        .floatingShadow()
        .frame(maxWidth: Metrics.readingWidth)
        .padding(.horizontal, 30)
        .padding(.bottom, 18)
    }
}

private struct BusyThread: View {
    @Environment(AppModel.self) private var model
    let items: [BusyChatItem]

    @State private var firstID: UUID?
    @State private var scroll = ScrollPosition(edge: .bottom)
    @State private var following = true
    @State private var viewportHeight: CGFloat = 0

    private static let pageSize = 60

    var body: some View {
        // Keep the first message by identity so a new arrival never pushes what he is reading out.
        let start = firstID.flatMap { id in items.firstIndex { $0.id == id } }
            ?? max(0, items.count - Self.pageSize)
        ScrollView {
            LazyVStack(alignment: .leading, spacing: Metrics.sectionGap) {
                if start > 0 {
                    Button("Earlier messages") {
                        let keep = items[start].id
                        following = false
                        firstID = items[max(0, start - Self.pageSize)].id
                        scroll.scrollTo(id: keep, anchor: .top)
                    }
                    .buttonStyle(.bulava(.quiet))
                    .frame(maxWidth: .infinity)
                }
                ForEach(items[start...]) { item in
                    switch item {
                    case .mine(let entry):
                        mine(entry)
                    case .agent(let entry, let text, let pictures):
                        BusyAnswer(entry: entry, text: text, pictures: pictures)
                    case .question(let entry):
                        QuestionEntry(entry: entry)
                    }
                }
            }
            .scrollTargetLayout()
            .frame(maxWidth: Metrics.readingWidth, alignment: .leading)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 30)
            .padding(.top, 26)
            .padding(.bottom, 24)
            // Put the space above short threads inside the content so it does not expand the scroll edge.
            .frame(minHeight: viewportHeight, alignment: .bottom)
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { viewportHeight = $0 }
        .scrollPosition($scroll)
        .defaultScrollAnchor(.bottom, for: .initialOffset)
        .onScrollGeometryChange(for: Bool.self) { geometry in
            geometry.contentSize.height - geometry.visibleRect.maxY <= TailFollow.slack
        } action: { _, atBottom in
            following = atBottom
        }
        .onChange(of: items.last?.id, initial: true) { _, _ in
            firstID = items[start...].first?.id
            if following { scroll.scrollTo(edge: .bottom) }
        }
        .overlay {
            if items.isEmpty {
                Text("Write as you would to a colleague. While Night Shift works, it reads new messages after its next step and answers here.")
                    .messageStyle()
                    .foregroundStyle(Palette.textSecondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 360)
                    .padding(.horizontal, 30)
            }
        }
        .accessibilityIdentifier("busy.thread")
    }

    private func mine(_ entry: ConversationEntry) -> some View {
        let delivery = model.busyDelivery(of: entry)
        let replaced = entry.delivery == .replaced
        let bubble = RoundedRectangle(cornerRadius: Metrics.radiusCard, style: .continuous)
        return VStack(alignment: .trailing, spacing: 5) {
            if !entry.text.isEmpty {
                Text(verbatim: entry.text)
                    .messageStyle()
                    .foregroundStyle(replaced ? Palette.textFaint : Palette.text)
                    .strikethrough(replaced, color: Palette.textFaint)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(12)
                    .background(bubble.fill(Palette.panel))
                    .overlay(bubble.strokeBorder(Palette.line, lineWidth: 1))
            }
            if !entry.attachments.isEmpty {
                AttachmentStrip(attachments: entry.attachments)
            }
            receipt(delivery)
                .font(Typo.meta)
                .foregroundStyle(delivery == .failed ? Palette.red : Palette.textTertiary)
        }
        .frame(maxWidth: MarkdownProse.proseWidth, alignment: .trailing)
        .padding(.leading, 25)
        .frame(maxWidth: .infinity, alignment: .trailing)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("busy.message.mine")
    }

    @ViewBuilder private func receipt(_ delivery: BusyDelivery) -> some View {
        switch delivery {
        case .sending: Text("Sending…")
        case .waitingForStep: Text("Will read after its next step")
        case .queued: Text("In line")
        case .read(let date): Text("Read \(Fmt.clock(date))")
        case .sent: EmptyView()
        case .failed: Text("Not delivered")
        }
    }
}

private struct BusyAnswer: View {
    @Environment(AppModel.self) private var model
    @Environment(\.motionEnabled) private var motionEnabled
    let entry: ConversationEntry
    let text: String
    let pictures: [ArtifactRef]

    @State private var expanded = false
    @State private var overflows = false

    // Markdown can span several text views. Measure the whole answer before clipping it.
    nonisolated private static let previewHeight: CGFloat = 14 * (17 + ProseInk.bodyLineSpacing)

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 7) {
                // Who said it: a chat in Codex's hands answers as Codex.
                EngineGlyph(engine: entry.kind == .codex ? .codex : .claude, size: 15,
                            tint: entry.kind == .codex ? Palette.textSecondary : Palette.orange)
                    .accessibilityHidden(true)
                Text(entry.kind == .codex ? "Codex" : "Claude").font(Typo.control).foregroundStyle(Palette.textSecondary)
                Text(Fmt.clock(BusyChatItem.saidAt(entry))).font(Typo.meta).foregroundStyle(Palette.textTertiary)
            }
            if !text.isEmpty {
                BlockView(block: .markdown(id: "busy-text", text), artifactBase: model.artifactBase,
                          entryID: entry.id, productID: entry.productID, chatID: entry.chatID)
                    .fixedSize(horizontal: false, vertical: true)
                    .onGeometryChange(for: Bool.self) { geometry in
                        geometry.size.height > Self.previewHeight
                    } action: { overflows = $0 }
                    .frame(maxHeight: expanded ? nil : Self.previewHeight, alignment: .topLeading)
                    .clipped()
                    .contentShape(Rectangle())
                if overflows {
                    Button {
                        withAnimation(motionEnabled ? Motion.expand : nil) { expanded.toggle() }
                    } label: {
                        Text(expanded ? "Show less" : "Show more")
                            .font(Typo.control)
                            .foregroundStyle(Palette.accent)
                    }
                    .buttonStyle(.plain)
                }
            }
            if !pictures.isEmpty {
                BlockView(block: .gallery(id: "busy-pictures", pictures), artifactBase: model.artifactBase,
                          entryID: entry.id, productID: entry.productID, chatID: entry.chatID)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("busy.message.agent")
    }
}
