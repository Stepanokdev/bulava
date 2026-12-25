import SwiftUI

struct CommandPalette: View {
    @Environment(AppModel.self) private var model

    @State private var query = ""
    @State private var selection = 0
    /// What is shown, and the query it was found for: a new letter keeps the last list until its
    /// own is ready, and "Nothing matches" is said only of the query typed.
    @State private var results: [SearchResult] = []
    @State private var resultsQuery = ""
    @State private var index: SearchIndex?
    /// Return pressed before the list for what is typed was ready: it opens that list's choice
    /// when it comes, never what an earlier query found. Kept through a change of the text: the
    /// letters typed just before Return reach `query` after the Return itself.
    @State private var submitPending = false
    @FocusState private var focused: Bool

    var body: some View {
        ZStack {

            Rectangle()
                .fill(Color.black.opacity(0.28))
                .ignoresSafeArea()
                .onTapGesture { close() }

            VStack(spacing: 0) {
                field
                if !results.isEmpty {
                    Hairline()
                    resultList
                } else if !query.isEmpty && resultsQuery == query {
                    Hairline()
                    Text("Nothing matches")
                        .font(Typo.caption)
                        .foregroundStyle(Palette.textFaint)
                        .padding(.vertical, 22)
                        .frame(maxWidth: .infinity)
                }
            }
            .frame(width: 560)
            .background(
                RoundedRectangle(cornerRadius: Metrics.radiusModal, style: .continuous)
                    .fill(Palette.panel)
                    .background(.ultraThinMaterial,
                                in: RoundedRectangle(cornerRadius: Metrics.radiusModal,
                                                     style: .continuous))
            )

            .clipShape(RoundedRectangle(cornerRadius: Metrics.radiusModal, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: Metrics.radiusModal, style: .continuous)
                    .strokeBorder(Palette.lineStrong, lineWidth: 1)
            )
            .modalShadow()
            .frame(maxHeight: .infinity, alignment: .top)
            .padding(.top, 120)
        }
        .onAppear {
            focused = true
            results = model.searchStart()
        }
        // Built once per opening, off the main thread; then every letter searches it there too.
        .task { index = await model.searchIndex() }
        .task(id: SearchKey(query: query, ready: index != nil)) { await find(query) }
        .transition(.opacity)
    }

    // MARK: - Field

    private var field: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 13))
                .foregroundStyle(Palette.textFaint)
            TextField("Product, chat or report…", text: $query)
                .textFieldStyle(.plain)
                .font(.system(size: 15))
                .focused($focused)
                .onChange(of: query) { _, _ in selection = 0 }
                .onSubmit { activate() }
                .onKeyPress(.downArrow) {
                    selection = min(selection + 1, max(0, results.count - 1)); return .handled
                }
                .onKeyPress(.upArrow) {
                    selection = max(selection - 1, 0); return .handled
                }
                .onKeyPress(.escape) { close(); return .handled }
                // Esc in a text field reaches AppKit as cancelOperation:, which the field editor
                // takes before a key press handler sees it.
                .onExitCommand { close() }
            KeyHint(keys: "esc")
        }
        .padding(.horizontal, 15)
        .frame(height: 50)
    }

    // MARK: - Results

    private var resultList: some View {
        ScrollView {
            VStack(spacing: 1) {
                ForEach(Array(results.enumerated()), id: \.element.id) { index, result in
                    Button { activate(result) } label: {
                        HStack(spacing: 10) {
                            icon(for: result)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(result.title)
                                    .font(Typo.panelRow)
                                    .foregroundStyle(Palette.text)
                                    .lineLimit(1)
                                Text(result.subtitle)
                                    .font(Typo.panelMeta)
                                    .foregroundStyle(Palette.textFaint)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 6)
                            Text(LocalizedStringKey(result.kind.labelKey))
                                .font(Typo.tag)
                                .foregroundStyle(Palette.textFaint)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                    }
                    .buttonStyle(.row(selected: index == selection, radius: 8))
                }
            }
            .padding(6)
        }
        .frame(maxHeight: 340)
    }

    @ViewBuilder private func icon(for result: SearchResult) -> some View {
        switch result.kind {
        case .product:
            ProductMonogram(initials: result.initials, selected: false)
        case .chat, .task, .report, .decision, .automation:
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Palette.panelRaised)
                .frame(width: 21, height: 21)
                .overlay(
                    Image(systemName: result.kind.symbol)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(Palette.textSecondary)
                )
        }
    }

    // MARK: - Searching

    private struct SearchKey: Equatable {
        var query: String
        var ready: Bool
    }

    private func find(_ typed: String) async {
        if typed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            results = model.searchStart()
            resultsQuery = typed
            if submitPending { activate() }
            return
        }
        guard let index else { return }
        // Typing fast, only the last letter is searched.
        try? await Task.sleep(for: .milliseconds(40))
        guard !Task.isCancelled else { return }
        let found = await SearchIndex.offMain { index.results(for: typed) }
        guard !Task.isCancelled else { return }
        results = found
        resultsQuery = typed
        selection = min(selection, max(0, found.count - 1))
        if submitPending { activate() }
    }

    private func activate() {
        guard resultsQuery == query else { submitPending = true; return }
        submitPending = false
        guard selection < results.count else { return }
        activate(results[selection])
    }

    private func activate(_ result: SearchResult) {
        close()
        if let id = result.automationID {
            model.navigate(to: .automation(id))
            return
        }
        if let path = result.reportPath {
            model.open(product: result.productID)
            model.openChatReport(path: path, title: result.title)
            return
        }
        if let chatID = result.chatID, let chat = model.conversations.chat(id: chatID) {
            if chat.archived { model.viewArchivedChat(chat) } else { model.openChat(chat) }
            return
        }
        model.open(product: result.productID)
        if let taskID = result.taskID, let task = model.backlog.task(id: taskID) {

            if result.kind == .report { model.openReport(task) }
        }
    }

    private func close() {
        query = ""
        model.searchPresented = false
    }
}

// MARK: - Result model

nonisolated struct SearchResult: Identifiable, Sendable {
    enum Kind: Sendable {
        case product, chat, task, report, decision, automation

        var labelKey: String {
            switch self {
            case .product:  "Product"
            case .chat:     "Chat"
            case .task:     "Task"
            case .report:   "Report"
            case .decision: "Decision"
            case .automation: "Automation"
            }
        }

        var symbol: String {
            switch self {
            case .product:  "square.grid.2x2"
            case .chat:     "bubble.left.and.bubble.right"
            case .task:     "circle.dotted"
            case .report:   "doc.text"
            case .decision: "flag"
            case .automation: "clock.arrow.2.circlepath"
            }
        }
    }

    var id: String
    var kind: Kind
    var title: String
    var subtitle: String
    var productID: UUID
    var taskID: UUID?
    var chatID: UUID? = nil
    var reportPath: String? = nil
    var initials: String = ""
    var automationID: UUID? = nil
}
