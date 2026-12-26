import SwiftUI
import AppKit
import OSLog

struct Composer: View {
    @Environment(AppModel.self) private var model
    @Environment(\.surfaceShown) private var surfaceShown
    /// The chat's drop area, told when a drag is over the field — see `ChatFileDrop`.
    @Environment(ChatFileDropState.self) private var fileDrop: ChatFileDropState?
    let productID: UUID

    @State private var voice = VoiceRecorder()
    @State private var editorHeight: CGFloat = GrowingMessageEditor.minimumHeight
    @State private var focused = false
    @State private var slashCommands: [ClaudeSlashCommand] = []
    @State private var commandSelection = 0
    @State private var autocompleteDismissed = false

    /// The words in the field ARE the product's draft, not a copy of it.
    ///
    /// The field used to keep its own `@State` and read the draft only when it appeared, so
    /// anything else that wrote the draft — "Stop and edit" handing the message back, a
    /// transcription finishing — went into a store the open field never looked at again. The
    /// message left the thread and its words turned up nowhere.
    /// The open chat's own field. Each chat keeps its words and files apart from the others.
    private var slot: UUID { model.draftSlot(for: productID) }
    private var text: String { model.draftText(slot: slot) }
    private var textBinding: Binding<String> {
        let slot = slot
        return Binding(get: { model.draftText(slot: slot) },
                       set: { model.setDraftText($0, slot: slot) })
    }

    private var chatID: UUID? { model.conversations.currentChatID(for: productID) }
    private var attachments: [Attachment] { model.draftAttachments(slot: slot) }
    private var isSending: Bool {
        chatID.map { model.sendingChatIDs.contains($0) || model.movingChatFolders.contains($0) } ?? false
    }
    private var isWorking: Bool { model.isDirectChatBusy(chatID) }
    private var isStopping: Bool { chatID.map { model.stoppingChatIDs.contains($0) } ?? false }
    /// Dropped files still being read. The message waits for them: sent now, it would go without.
    private var incoming: [IncomingAttachment] { model.incomingAttachments(slot: slot) }
    private var canSend: Bool {
        guard incoming.isEmpty else { return false }
        return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty
    }
    private var commandQuery: SlashCommandQuery? { SlashCommandQuery(text) }
    private var matchingCommands: [ClaudeSlashCommand] {
        commandQuery?.matches(in: slashCommands) ?? []
    }
    private var autocompleteVisible: Bool {
        focused && !autocompleteDismissed && !matchingCommands.isEmpty
    }
    private var commandMenuHeight: CGFloat {
        let rows = min(matchingCommands.count, SlashCommandMenu.maximumVisibleRows)
        let spacing = max(0, rows - 1)
        return CGFloat(rows) * SlashCommandMenu.rowHeight + CGFloat(spacing) * 2 + 12
    }

    var body: some View {
        field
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
            .onChange(of: model.composerFocusRequest) { _, _ in focused = true }
            // Hidden under a section, the microphone stops and what was said goes into the draft
            // of the chat it was said in — its indicator and its stop button are not on screen.
            .onChange(of: surfaceShown) { _, shown in
                if !shown, voice.isRecording { stopVoice() }
            }
            .onChange(of: text) { previous, next in
                commandSelection = 0
                autocompleteDismissed = false
                if SlashCommandQuery(previous) == nil, SlashCommandQuery(next) != nil {
                    _Concurrency.Task { await reloadSlashCommands() }
                }
            }
            .onChange(of: focused) { _, isFocused in
                guard isFocused else { return }
                _Concurrency.Task { await reloadSlashCommands() }
            }
            .task(id: commandRootsKey) { await reloadSlashCommands() }
    }

    // MARK: - Field

    /// The chat is over: there is nowhere for a message to go, so the field is not offered.
    private var closure: ChatClosure? { model.chatClosure(chatID) }

    @ViewBuilder private var field: some View {
        if let closure {
            ClosedComposer(closure: closure)
        } else {
            openField
        }
    }

    private var openField: some View {
        composerSurface
            .overlay(alignment: .top) {
                if autocompleteVisible {
                    SlashCommandMenu(commands: matchingCommands,
                                     selection: commandSelection,
                                     onHighlight: { commandSelection = $0 },
                                     onChoose: completeCommand)
                        .frame(height: commandMenuHeight)
                        .offset(y: -commandMenuHeight - 8)
                        .transition(.opacity.combined(with: .scale(scale: 0.98,
                                                                  anchor: .bottom)))
                }
            }
            .zIndex(10)
            .animation(Motion.hover, value: autocompleteVisible)
    }

    private var composerSurface: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !attachments.isEmpty || !incoming.isEmpty { attachmentChips }

            ZStack(alignment: .topLeading) {
                GrowingMessageEditor(text: textBinding,
                                     height: $editorHeight,
                                     focused: $focused,
                                     shown: surfaceShown,
                                     yieldKeyboard: model.searchPresented,
                                     onSend: send,
                                     onAutocompleteKey: handleAutocompleteKey,
                                     onPaste: paste,
                                     onAttachmentDrop: { model.importDrop(from: $0, slot: slot) },
                                     onAttachmentDrag: { fileDrop?.overField = $0 })
                    .frame(height: editorHeight)

                if text.isEmpty {
                    Text(placeholder)
                        .font(Typo.message)
                        .foregroundStyle(Palette.textFaint)
                        .padding(.top, 3)
                        .allowsHitTesting(false)
                }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 4)

            controls
        }
        .padding(.horizontal, 10)
        .padding(.top, 9)
        .padding(.bottom, 8)
        .background(
            RoundedRectangle(cornerRadius: Metrics.radiusModal, style: .continuous)
                .fill(Palette.panel.opacity(0.92))
                .background(.ultraThinMaterial,
                            in: RoundedRectangle(cornerRadius: Metrics.radiusModal, style: .continuous))
        )
        .overlay(
            RoundedRectangle(cornerRadius: Metrics.radiusModal, style: .continuous)
                .strokeBorder(focused ? Palette.selectedBorder : Palette.lineStrong, lineWidth: 1)
        )
        .floatingShadow()
        .animation(Motion.hover, value: focused)
    }

    // MARK: - Controls

    private var controls: some View {
        HStack(spacing: 5) {
            Button { attachFiles() } label: { Image(systemName: "plus") }
                .buttonStyle(.icon(size: 28, glyph: 13))
                .help(Text("Attach files"))

            RunControl(hasLiveClaudeSession: hasLiveClaudeSession, chatID: chatID)

            if model.settings.chatMode.usesClaude {
                PipelinePicker(chatID: chatID)
            }

            sessionLabel
                .layoutPriority(-1)

            Spacer(minLength: 8)

            if voice.isRecording { recordingMeter }
            if voice.phase.isTranscribing { transcribingRow }

            Button { voice.isRecording ? stopVoice() : startVoice() } label: {
                Image(systemName: voice.isRecording ? "stop.fill" : "mic")
            }
            .buttonStyle(.icon(size: 28, glyph: 13,
                               tint: voice.isRecording ? Palette.red : Palette.textSecondary))
            .disabled(voice.phase.isTranscribing)
            .help(Text(voice.isRecording ? "Stop recording" : "Say it instead"))

            Button { isWorking ? model.stopDirectChat(chatID) : send() } label: {

                Image(systemName: isWorking ? "stop.fill" : "arrow.up")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(isWorking || canSend ? Palette.content : Palette.textFaint)
                    .frame(width: 28, height: 28)
                    .background {
                        if isWorking || canSend {
                            Circle().fill(Palette.text)
                        } else {
                            Circle().strokeBorder(Palette.lineStrong, lineWidth: 1)
                        }
                    }
            }
            .buttonStyle(.plain)
            .disabled(isWorking ? isStopping : (!canSend || isSending))
            .help(isWorking ? Text("Stop the answer") :
                  incoming.isEmpty ? Text("Send (↵) · New line (⇧↵ or ⌥↵)") :
                  Text("The message waits for its files"))
        }
    }

    // MARK: - What this message runs on

    /// Whether this chat has a live Claude session, which keeps the model it was started with.
    private var hasLiveClaudeSession: Bool {
        guard model.settings.chatMode.usesClaude, let chatID else { return false }
        return model.conversations.chat(id: chatID)?.session?.claudeSessionID != nil
    }

    private var sessionLabel: some View {
        HStack(spacing: 5) {
            WhereItWorksControl(productID: productID, chatID: chatID)
            if isWorking {
                Text("·")
                Text(model.directWaitReason(for: chatID))
                    .lineLimit(1)
            }
        }
        .font(Typo.meta)
        .foregroundStyle(Palette.textFaint)
        .padding(.leading, 2)
        .lineLimit(1)
    }

    private var commandRoots: SlashCommandCatalog.Roots {
        model.slashCommandRoots(for: productID, chatID: chatID)
    }

    private var commandRootsKey: String {
        ([commandRoots.primaryProject?.path ?? "-"] + commandRoots.addedProjects.map(\.path))
            .joined(separator: "\n")
    }

    private var placeholder: LocalizedStringKey {
        "Message Night Shift…"
    }

    // MARK: - Attachments

    /// The draft's attachments, as the pictures they are.
    ///
    /// A row of grey chips with a generic glyph told him nothing about what he had just attached
    /// — which of four screenshots, whether the PDF was the right one. Same card as inside a
    /// message, one size smaller, with the remove button on top of it.
    private var attachmentChips: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 6) {
                ForEach(attachments) { attachment in
                    AttachmentThumb(attachment: attachment, compact: true)
                        .overlay(alignment: .topTrailing) {
                            attachmentDismissButton(Text("Remove this attachment")) {
                                model.removeDraftAttachment(attachment.id, slot: slot)
                            }
                        }
                }
                ForEach(incoming) { file in
                    incomingChip(file)
                        .overlay(alignment: .topTrailing) {
                            attachmentDismissButton(Text("Stop adding this file")) {
                                model.dropIncomingAttachment(file.id, slot: slot)
                            }
                        }
                }
            }
            .padding(.horizontal, 4)
            .padding(.top, 5)
            .padding(.bottom, 8)
        }
        .scrollIndicators(.never)
        .frame(maxHeight: 62)
    }

    private func incomingChip(_ file: IncomingAttachment) -> some View {
        let adding = Text("Adding…")
        let name = file.name.flatMap { $0.isEmpty ? nil : $0 }
        let title = name.map { Text(verbatim: $0) } ?? adding
        let shape = RoundedRectangle(cornerRadius: Metrics.radiusChip, style: .continuous)

        return HStack(spacing: 9) {
            ProgressView()
                .controlSize(.small)
                .frame(width: 38, height: 38)
            title
                .font(Typo.panelRow)
                .foregroundStyle(Palette.text)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .padding(6)
        .frame(maxWidth: 210, alignment: .leading)
        .background(shape.fill(Palette.panelMuted))
        .overlay(shape.strokeBorder(Palette.line, lineWidth: 1))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(name == nil ? Text("") : adding)
    }

    private func attachmentDismissButton(_ label: Text, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: "xmark.circle.fill")
                .font(.system(size: 12))
                .foregroundStyle(Palette.textSecondary)
                .background(Circle().fill(Palette.panel))
        }
        .buttonStyle(.plain)
        .help(label)
        .accessibilityLabel(label)
        .offset(x: 5, y: -5)
    }

    private func symbol(for kind: AttachmentKind) -> String {
        switch kind {
        case .image: "photo"
        case .audio: "waveform"
        case .file:  "doc"
        case .link:  "link"
        }
    }

    // MARK: - Voice meter

    /// Reading the words takes a moment, and a first-ever dictation has a model to fetch. Both
    /// used to be a completely still window, which reads as a hang rather than as work.
    private var transcribingRow: some View {
        HStack(spacing: 6) {
            ProgressView().controlSize(.mini)
            Text(voice.phase.note ?? String(localized: "Reading what you said…"))
                .font(Typo.meta)
                .foregroundStyle(Palette.textSecondary)
                .lineLimit(1)
        }
        .transition(.opacity)
    }

    private var recordingMeter: some View {
        HStack(spacing: 6) {
            Text(Fmt.elapsed(voice.elapsed))
                .font(Typo.panelMeta)
                .monospacedDigit()
                .foregroundStyle(Palette.red)
            Capsule()
                .fill(Palette.red.opacity(0.25))
                .frame(width: 44, height: 3)
                .overlay(alignment: .leading) {
                    Capsule()
                        .fill(Palette.red)
                        .frame(width: max(2, 44 * min(max(voice.level, 0), 1)))
                }
        }
    }

    // MARK: - Actions

    private func send() {
        guard canSend, !isSending else { return }
        let body = text
        let files = model.takeDraftAttachments(slot: slot)
        model.setDraftText("", slot: slot)

        editorHeight = GrowingMessageEditor.minimumHeight
        model.send(body, attachments: files)
    }

    private func paste(_ pasteboard: NSPasteboard) -> Bool {
        model.importPasteboard(pasteboard, slot: slot)
    }

    private func handleAutocompleteKey(_ key: ComposerAutocompleteKey) -> Bool {
        guard autocompleteVisible else { return false }
        switch key {
        case .previous:
            commandSelection = max(0, commandSelection - 1)
        case .next:
            commandSelection = min(matchingCommands.count - 1, commandSelection + 1)
        case .complete:
            completeCommand(commandSelection)
        case .dismiss:
            autocompleteDismissed = true
        }
        return true
    }

    private func completeCommand(_ index: Int) {
        guard matchingCommands.indices.contains(index) else { return }
        model.setDraftText(matchingCommands[index].invocation + " ", slot: slot)
        focused = true
    }

    private func reloadSlashCommands() async {
        let roots = commandRoots
        let discovered = await _Concurrency.Task.detached(priority: .utility) {
            SlashCommandCatalog.discover(roots)
        }.value
        slashCommands = discovered
        commandSelection = min(commandSelection, max(0, matchingCommands.count - 1))
    }

    private func attachFiles() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        // The chat the panel was opened from: the phone can switch the open one meanwhile.
        let slot = slot
        guard panel.runModal() == .OK else { return }
        model.importFiles(panel.urls, slot: slot)
    }

    private func startVoice() {
        // Before anything is awaited: the permission question can take as long as he likes, and
        // the chat on screen when he pressed the mic is the one the words are for.
        let product = productID
        model.beginDictation(for: product)
        _Concurrency.Task {
            // Asked once macOS has answered about the microphone, before anything records: if he
            // left for a section meanwhile, the recording is not begun at all.
            guard let failure = await voice.start(stillWanted: { model.route.productID == product }) else { return }
            if failure != .alreadyRecording { model.cancelDictation(for: product) }
            switch failure {
            case .alreadyRecording, .noLongerWanted:
                break
            case .permissionDenied:
                model.toast = ToastMessage(text: String(localized: "Bulava needs microphone access to take dictation"),
                                           kind: .error)
            case .recorderFailed(let why):

                model.toast = ToastMessage(text: String(format: String(localized: "Could not start recording: %@"), why),
                                           kind: .error)
                Log.lifecycle.error("voice recorder failed: \(why, privacy: .public)")
            }
        }
    }

    private func stopVoice() {
        guard let result = voice.stop() else { return }
        // The words belong to the chat the recording was started in — fixed when he pressed the
        // mic, not now: he may have moved to another chat while talking, and again while the
        // words are read.
        let recordedIn = model.takeDictationSlot(for: productID)
        _Concurrency.Task {
            let transcript = await voice.transcribe(url: result.url, language: dictationLanguage)
            if let transcript, !transcript.isEmpty {
                // Dictation is typing with your voice. Attaching the recording as well — which
                // it used to do every time — sends the agent an audio file nobody asked for
                // beside the words it already has.
                model.appendToDraft(transcript, slot: recordedIn)
                try? FileManager.default.removeItem(at: result.url)
            } else if var attachment = model.capture.importFile(from: result.url) {
                // Only when the words could not be read: the recording is then the only thing
                // that survived, and throwing it away would lose what he said.
                attachment.durationSeconds = result.duration
                attachment.kind = .audio
                model.addDraftAttachment(attachment, slot: recordedIn)
                model.toast = ToastMessage(text: String(localized: "Kept the recording — could not transcribe it"),
                                           kind: .info)
                try? FileManager.default.removeItem(at: result.url)
            } else {
                // Neither the words nor a copy: the original stays where it was recorded, which is
                // a folder of Bulava's own and not a temporary one, and he is told where.
                NSWorkspace.shared.activateFileViewerSelecting([result.url])
                model.toast = ToastMessage(text: String(localized: "Could not make out the dictation. The recording is kept in Finder."),
                                           kind: .error)
            }
        }
    }

    /// The language dictation is decoded in — his own setting, never the machine's locale.
    private var dictationLanguage: String {
        model.settings.dictationLanguage.code(interface: model.settings.interfaceLanguage)
    }
}

// MARK: - Slash command completion

private struct SlashCommandMenu: View {
    static let maximumVisibleRows = 7
    static let rowHeight: CGFloat = 46

    let commands: [ClaudeSlashCommand]
    let selection: Int
    let onHighlight: (Int) -> Void
    let onChoose: (Int) -> Void

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(Array(commands.enumerated()), id: \.element.id) { index, command in
                        Button { onChoose(index) } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(alignment: .firstTextBaseline, spacing: 7) {
                                    Text(command.invocation)
                                        .font(Typo.mono(11.5).weight(.semibold))
                                        .foregroundStyle(Palette.text)
                                    if !command.argumentHint.isEmpty {
                                        Text(command.argumentHint)
                                            .font(Typo.mono(9.5))
                                            .foregroundStyle(Palette.textFaint)
                                            .lineLimit(1)
                                    }
                                    Spacer(minLength: 8)
                                }
                                if !command.description.isEmpty {
                                    Text(command.description)
                                        .font(Typo.caption)
                                        .foregroundStyle(Palette.textSecondary)
                                        .lineLimit(1)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 10)
                            .frame(height: Self.rowHeight)
                        }
                        .buttonStyle(.row(selected: index == selection,
                                          radius: Metrics.radiusControl))
                        .onHover { hovering in
                            if hovering { onHighlight(index) }
                        }
                        .id(command.id)
                        .accessibilityIdentifier("slash-command-\(command.id)")
                        .accessibilityLabel(command.invocation)
                        .accessibilityValue(command.description)
                    }
                }
                .padding(6)
            }
            .scrollIndicators(.automatic)
            .onChange(of: selection) { _, next in
                guard commands.indices.contains(next) else { return }
                withAnimation(Motion.hover) {
                    proxy.scrollTo(commands[next].id, anchor: .center)
                }
            }
        }
        .background(
            RoundedRectangle(cornerRadius: Metrics.radiusPanel, style: .continuous)
                .fill(Palette.panel.opacity(0.96))
                .background(.ultraThinMaterial,
                            in: RoundedRectangle(cornerRadius: Metrics.radiusPanel,
                                                style: .continuous))
        )
        .overlay(
            RoundedRectangle(cornerRadius: Metrics.radiusPanel, style: .continuous)
                .strokeBorder(Palette.lineStrong, lineWidth: Metrics.hairline)
        )
        .clipShape(RoundedRectangle(cornerRadius: Metrics.radiusPanel, style: .continuous))
        .floatingShadow()
    }
}

// MARK: - Growing native editor

nonisolated enum ComposerReturnAction: Equatable {
    case send
    case newline
    case system
}

nonisolated enum ComposerKeyPolicy {

    /// Which modifiers turn Return into a line break instead of a send.
    ///
    /// Shift is the one people arrive with — every chat window they have ever used breaks a line
    /// that way, and reaching for it here sent the message half-written. Option was here first and
    /// stays, because fingers that learned it should not have to unlearn it.
    static func wantsNewline(shift: Bool, option: Bool) -> Bool { shift || option }

    static func returnAction(newline: Bool, hasMarkedText: Bool) -> ComposerReturnAction {
        if hasMarkedText { return .system }
        return newline ? .newline : .send
    }

    static func autocompleteAction(keyCode: UInt16, newline: Bool,
                                   hasMarkedText: Bool) -> ComposerAutocompleteKey? {
        guard !hasMarkedText else { return nil }
        switch keyCode {
        case 126: return .previous
        case 125: return .next
        case 48: return .complete
        case 53: return .dismiss
        // Return picks the highlighted completion — unless it is being used to break a line, in
        // which case it is not a choice about the list at all.
        case 36, 76: return newline ? nil : .complete
        default: return nil
        }
    }
}

nonisolated enum ComposerAutocompleteKey: Equatable {
    case previous
    case next
    case complete
    case dismiss
}

final class MessageTextView: NSTextView {
    /// The clipboard ⌘V reads. Only a test sets another one.
    var clipboard = NSPasteboard.general
    var onSend: @MainActor () -> Void = {}
    var onAutocompleteKey: @MainActor (ComposerAutocompleteKey) -> Bool = { _ in false }
    var onPaste: @MainActor (NSPasteboard) -> Bool = { _ in false }
    var onAttachmentDrop: @MainActor (NSPasteboard) -> Bool = { _ in false }
    var onAttachmentDrag: @MainActor (Bool) -> Void = { _ in }

    // ⌘V of a screenshot or a file used to land on a text view that takes neither — it is plain
    // text only, by design — and so did nothing at all. The composer takes the contents as an
    // attachment instead; anything it does not claim is still an ordinary text paste.
    override func paste(_ sender: Any?) {
        if onPaste(clipboard) { return }
        super.paste(sender)
    }

    // A plain text view tells AppKit it cannot read a picture, and with only a picture on the
    // clipboard AppKit then switches Paste off: ⌘V beeped and `paste(_:)` was never called, so
    // the code above had nothing to do. Copied files passed only because a text view reads them
    // as their paths.
    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(paste(_:)), isEditable,
           AttachmentPasteboard.hasAttachments(clipboard) { return true }
        return super.validateUserInterfaceItem(item)
    }

    // MARK: Drops
    //
    // With the keyboard in it the field is the drag's destination in place of the chat around it:
    // a dropped file went in as the text of its path, a dropped picture was refused. The field
    // leaves files and pictures to the chat, and takes them itself when they come with something it
    // does accept — a picture from a web page brings its address along.

    private var draggingAttachments = false {
        didSet { if draggingAttachments != oldValue { onAttachmentDrag(draggingAttachments) } }
    }

    override var acceptableDragTypes: [NSPasteboard.PasteboardType] {
        super.acceptableDragTypes.filter { !AttachmentPasteboard.isAttachmentType($0) }
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        draggingAttachments = AttachmentPasteboard.dragHasAttachments(sender.draggingPasteboard)
        return draggingAttachments ? .copy : super.draggingEntered(sender)
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        draggingAttachments ? .copy : super.draggingUpdated(sender)
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        draggingAttachments = false
        super.draggingExited(sender)
    }

    override func prepareForDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        draggingAttachments || super.prepareForDragOperation(sender)
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        guard draggingAttachments else { return super.performDragOperation(sender) }
        guard onAttachmentDrop(sender.draggingPasteboard) else {
            draggingAttachments = false
            return false
        }
        return true
    }

    override func concludeDragOperation(_ sender: (any NSDraggingInfo)?) {
        guard draggingAttachments else { return super.concludeDragOperation(sender) }
        draggingAttachments = false
    }

    override func keyDown(with event: NSEvent) {
        let isReturn = event.keyCode == 36 || event.keyCode == 76
        let newline = ComposerKeyPolicy.wantsNewline(
            shift: event.modifierFlags.contains(.shift),
            option: event.modifierFlags.contains(.option))
        let autocompleteKey = ComposerKeyPolicy.autocompleteAction(
            keyCode: event.keyCode,
            newline: newline,
            hasMarkedText: hasMarkedText()
        )
        if let autocompleteKey, onAutocompleteKey(autocompleteKey) { return }
        guard isReturn else {
            super.keyDown(with: event)
            return
        }

        switch ComposerKeyPolicy.returnAction(
            newline: newline,
            hasMarkedText: hasMarkedText()
        ) {
        case .send:
            onSend()
        case .newline:
            insertNewline(nil)
        case .system:
            super.keyDown(with: event)
        }
    }
}

private struct GrowingMessageEditor: NSViewRepresentable {

    static let minimumHeight: CGFloat = Metrics.composerRestingHeight
    static let maximumHeight: CGFloat = 164

    @Binding var text: String
    @Binding var height: CGFloat
    @Binding var focused: Bool
    /// False while the conversation is kept hidden under a section: the field gives up the
    /// keyboard and does not take it back, or typing on the Browser screen went into a composer
    /// nobody could see (20 Dec).
    let shown: Bool
    /// The search palette is over the window and has the keyboard: the field does not take it back.
    let yieldKeyboard: Bool
    let onSend: @MainActor () -> Void
    let onAutocompleteKey: @MainActor (ComposerAutocompleteKey) -> Bool
    let onPaste: @MainActor (NSPasteboard) -> Bool
    let onAttachmentDrop: @MainActor (NSPasteboard) -> Bool
    let onAttachmentDrag: @MainActor (Bool) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasHorizontalScroller = false
        scrollView.hasVerticalScroller = false
        scrollView.autohidesScrollers = true

        let textView = MessageTextView(frame: NSRect(x: 0, y: 0, width: 100,
                                                     height: Self.minimumHeight))
        textView.delegate = context.coordinator
        textView.drawsBackground = false
        textView.isRichText = false
        textView.importsGraphics = false
        textView.isHorizontallyResizable = false
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width]
        textView.minSize = NSSize(width: 0, height: Self.minimumHeight)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude,
                                  height: CGFloat.greatestFiniteMagnitude)
        textView.textContainerInset = NSSize(width: 0, height: 2)
        textView.textContainer?.lineFragmentPadding = 0
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.containerSize = NSSize(width: 100,
                                                       height: CGFloat.greatestFiniteMagnitude)
        textView.font = .systemFont(ofSize: 13.5)
        textView.textColor = .labelColor
        textView.insertionPointColor = .controlAccentColor
        textView.string = text
        textView.onSend = onSend
        textView.onAutocompleteKey = onAutocompleteKey
        textView.onPaste = onPaste
        textView.onAttachmentDrop = onAttachmentDrop
        textView.onAttachmentDrag = onAttachmentDrag
        textView.setAccessibilityLabel(String(localized: "Message Night Shift…"))
        scrollView.documentView = textView

        // A narrower or wider window rewraps the same words onto a different number of lines.
        scrollView.contentView.postsFrameChangedNotifications = true
        context.coordinator.observeWidth(of: scrollView)

        context.coordinator.scheduleHeight(of: textView, in: scrollView)
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let textView = scrollView.documentView as? MessageTextView else { return }
        context.coordinator.parent = self
        textView.onSend = onSend
        textView.onAutocompleteKey = onAutocompleteKey
        textView.onPaste = onPaste
        textView.onAttachmentDrop = onAttachmentDrop
        textView.onAttachmentDrag = onAttachmentDrag
        if textView.string != text {
            textView.string = text
            textView.setSelectedRange(NSRange(location: (text as NSString).length, length: 0))
            textView.scrollRangeToVisible(textView.selectedRange())
            // Not here and now: this runs while SwiftUI is drawing, and a height written during
            // that pass can be dropped. That is how a long dictation landed in a field that stayed
            // one line tall.
            context.coordinator.scheduleHeight(of: textView, in: scrollView)
        }
        if !shown {
            if textView.window?.firstResponder === textView {
                DispatchQueue.main.async {
                    if textView.window?.firstResponder === textView { textView.window?.makeFirstResponder(nil) }
                }
            }
        } else if focused, textView.window?.firstResponder !== textView {
            // Never from the search palette: this runs on every update of the chat, a streamed
            // chunk included, and the letters he typed into the search went into the chat's draft
            // instead (23 Dec). Once it closes the field takes the keyboard back, as before.
            let yielding = yieldKeyboard
            DispatchQueue.main.async {
                guard let window = textView.window, window.firstResponder !== textView,
                      !yielding else { return }
                window.makeFirstResponder(textView)
            }
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: GrowingMessageEditor

        private var widthObserver: NSObjectProtocol?
        private var lastWidth: CGFloat = 0

        init(parent: GrowingMessageEditor) { self.parent = parent }

        isolated deinit {
            if let widthObserver { NotificationCenter.default.removeObserver(widthObserver) }
        }

        func observeWidth(of scrollView: NSScrollView) {
            widthObserver = NotificationCenter.default.addObserver(
                forName: NSView.frameDidChangeNotification, object: scrollView.contentView,
                queue: .main) { [weak self, weak scrollView] _ in
                MainActor.assumeIsolated {
                    guard let self, let scrollView,
                          let textView = scrollView.documentView as? NSTextView else { return }
                    let width = scrollView.contentView.bounds.width
                    guard abs(width - self.lastWidth) > 0.5 else { return }
                    self.lastWidth = width
                    self.scheduleHeight(of: textView, in: scrollView)
                }
            }
        }

        /// The height, on the next turn of the main loop — after the layout that set the text has
        /// given the text view its real width.
        func scheduleHeight(of textView: NSTextView, in scrollView: NSScrollView) {
            DispatchQueue.main.async { [weak self, weak textView, weak scrollView] in
                guard let self, let textView, let scrollView else { return }
                self.updateHeight(of: textView, in: scrollView)
            }
        }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? MessageTextView,
                  let scrollView = textView.enclosingScrollView else { return }
            parent.text = textView.string
            updateHeight(of: textView, in: scrollView)
        }

        func textDidBeginEditing(_ notification: Notification) { parent.focused = true }
        func textDidEndEditing(_ notification: Notification) { parent.focused = false }

        func updateHeight(of textView: NSTextView, in scrollView: NSScrollView) {
            guard let layoutManager = textView.layoutManager,
                  let textContainer = textView.textContainer else { return }
            layoutManager.ensureLayout(for: textContainer)
            let contentHeight = ceil(layoutManager.usedRect(for: textContainer).height
                                     + textView.textContainerInset.height * 2)
            let nextHeight = min(max(contentHeight, GrowingMessageEditor.minimumHeight),
                                 GrowingMessageEditor.maximumHeight)
            scrollView.hasVerticalScroller = contentHeight > GrowingMessageEditor.maximumHeight
            if abs(parent.height - nextHeight) > 0.5 { parent.height = nextHeight }
        }
    }
}

// MARK: - Attachment strip

struct AttachmentStrip: View {
    let attachments: [Attachment]

    var body: some View {
        WrappingHStack(horizontalSpacing: 7, verticalSpacing: 7) {
            ForEach(attachments) { attachment in
                AttachmentThumb(attachment: attachment)
            }
        }
    }
}

/// In place of the field, for a chat that can take no message: why, and the one thing that helps.
///
/// Not a disabled field. A greyed box with a cursor invites typing and then explains; this says it
/// first, in the same place and shape the field takes, so the conversation does not jump (22.10).
struct ClosedComposer: View {
    @Environment(AppModel.self) private var model
    let closure: ChatClosure

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: closure.passing ? "hourglass" : "checkmark.circle")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(Palette.textSecondary)
            // No fixedSize: the window works out its minimum size by proposing a zero width, and
            // text fixed to its full height at zero width is one letter per line, thousands of
            // points tall. The window grew to that, and the whole chat and sidebar went off its
            // top: 1.16 opened such a run as a blank page (22.10). Unfixed, text still wraps here,
            // because the inset gives it the height it asks for.
            Text(closure.message)
                .font(Typo.body)
                .foregroundStyle(Palette.textSecondary)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let automationID = closure.startAgain {
                Button(String(localized: "Run now")) { model.runAutomationNow(automationID) }
                    .buttonStyle(.bulava(.primary))
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .background(
            RoundedRectangle(cornerRadius: Metrics.radiusModal, style: .continuous)
                .fill(Palette.panel.opacity(0.92))
        )
        .overlay(
            RoundedRectangle(cornerRadius: Metrics.radiusModal, style: .continuous)
                .strokeBorder(Palette.lineStrong, lineWidth: 1)
        )
        .accessibilityElement(children: .combine)
    }
}
