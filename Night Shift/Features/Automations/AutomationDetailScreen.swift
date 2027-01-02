import AppKit
import SwiftUI

/// One automation: what it does, when it runs next, what it watches and saw last, and every run it
/// made. Quiet runs in a row fold into one line, so a year of "nothing new" is a sentence and the
/// runs that found something stand out.
struct AutomationDetailScreen: View {
    @Environment(AppModel.self) private var model
    let automationID: UUID

    @State private var editing: AutomationEditorRequest?
    @State private var confirmingDelete = false
    @State private var expandedQuiet: Set<UUID> = []
    @State private var headerWidth: CGFloat = 0

    private var automation: Automation? { model.automations.automation(id: automationID) }
    private var runs: [AutomationRun] { model.automations.runs(for: automationID) }

    var body: some View {
        if let automation {
            VStack(spacing: 0) {
                header(automation)
                Hairline()
                ScrollView {
                    VStack(alignment: .leading, spacing: Metrics.sectionGap) {
                        if let reason = automation.pausedReason, !automation.enabled {
                            pausedBanner(reason)
                        }
                        facts(automation)
                        briefCard(automation)
                        history
                    }
                    .frame(maxWidth: Metrics.readingWidth + 80, alignment: .leading)
                    .frame(maxWidth: .infinity)
                    .padding(18)
                }
            }
            .background(Palette.content)
            .sheet(item: $editing) { request in AutomationEditor(request: request).id(request.id) }
            .confirmationDialog(Text("Delete “\(automation.name)”?"), isPresented: $confirmingDelete,
                                titleVisibility: .visible) {
                Button("Delete", role: .destructive) {
                    if let problem = model.deleteAutomation(automationID) {
                        model.toast = ToastMessage(text: problem, kind: .info)
                    }
                }
                Button("Keep", role: .cancel) {}
            } message: {
                Text("It stops running. The conversations of its runs stay in the product's archive.")
            }
            .onAppear { seeFailures() }
        }
    }

    // MARK: Header

    private func header(_ automation: Automation) -> some View {
        // Side by side while there is room; in a narrow column the actions go under the title and
        // wrap, instead of squeezing the name to nothing. One set of views either way, so each
        // keyboard shortcut is there once.
        let stacked = headerWidth > 0 && headerWidth < 600
        let layout = stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
                             : AnyLayout(HStackLayout(alignment: .center, spacing: 10))
        return layout {
            HStack(alignment: .center, spacing: 10) {
                Button { model.navigate(to: .automations) } label: { Image(systemName: "chevron.left") }
                    .buttonStyle(.icon(size: 26, glyph: 11))
                    .help(Text("All automations"))
                    .accessibilityLabel(Text("All automations"))
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: automation.name)
                        .screenTitleStyle()
                        .foregroundStyle(Palette.text)
                        .lineLimit(1)
                    Text(verbatim: AutomationPresentation.triggerLine(automation.trigger))
                        .font(Typo.caption)
                        .foregroundStyle(Palette.textTertiary)
                }
            }
            if !stacked { Spacer(minLength: 8) }
            WrappingHStack(horizontalSpacing: 10, verticalSpacing: 8, maximumUnproposedWidth: .infinity) {
                Toggle(isOn: Binding(get: { automation.enabled },
                                     set: { model.setAutomationEnabled(automationID, $0) })) {
                    Text(automation.enabled ? "On" : "Off")
                        .font(Typo.control)
                        .foregroundStyle(Palette.textSecondary)
                }
                .toggleStyle(.switch)
                .controlSize(.small)
                Button { model.runAutomationNow(automationID) } label: { Label("Run now", systemImage: "play.fill") }
                    .buttonStyle(.bulava(.primary))
                    .keyboardShortcut("r", modifiers: [.command, .option])
                Button("Edit") { editing = .edit(automationID) }
                    .buttonStyle(.bulava(.secondary))
                    .keyboardShortcut("e", modifiers: .command)
                Menu {
                    Button("Delete automation…", role: .destructive) { confirmingDelete = true }
                } label: {
                    Image(systemName: "ellipsis")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help(Text("More actions"))
                .accessibilityLabel(Text("More actions"))
            }
            .fixedSize(horizontal: !stacked, vertical: false)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { headerWidth = $0 }
    }

    private func pausedBanner(_ reason: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "pause.circle.fill").foregroundStyle(Palette.orange)
            Text(verbatim: reason)
                .font(Typo.body)
                .foregroundStyle(Palette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button("Switch back on") { model.setAutomationEnabled(automationID, true) }
                .buttonStyle(.bulava(.secondary))
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: Metrics.radiusPanel, style: .continuous).fill(Palette.orangeSoft))
    }

    // MARK: Facts

    private func facts(_ automation: Automation) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            ForEach(Array(AutomationPresentation.facts(automation, model: model).enumerated()), id: \.offset) { _, fact in
                factRow(fact.symbol, fact.text, detail: fact.detail,
                        tint: fact.tone == .attention ? Palette.orange : fact.tone == .active ? Palette.accent : Palette.textSecondary)
            }
            if let fix = automation.watch?.lastErrorFix, automation.watch?.lastError?.isEmpty == false, let url = fix.url {
                Button(fix == .openMail ? "Open Mail" : "Open Privacy settings") { NSWorkspace.shared.open(url) }
                    .buttonStyle(.bulava(.secondary))
                    .padding(.leading, 24)
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: Metrics.radiusPanel, style: .continuous).fill(Palette.panel))
        .overlay(RoundedRectangle(cornerRadius: Metrics.radiusPanel, style: .continuous).strokeBorder(Palette.line, lineWidth: 1))
    }

    private func factRow(_ symbol: String, _ text: String, detail: String? = nil, tint: Color = Palette.textSecondary) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: symbol)
                .font(.system(size: 11))
                .foregroundStyle(Palette.textFaint)
                .frame(width: 16)
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: text)
                    .font(Typo.body)
                    .foregroundStyle(tint)
                    .fixedSize(horizontal: false, vertical: true)
                if let detail {
                    Text(verbatim: detail)
                        .font(Typo.caption)
                        .foregroundStyle(Palette.textTertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                        .help(Text(verbatim: detail))
                }
            }
        }
    }

    private func briefCard(_ automation: Automation) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            PanelTitle("What it does") {
                if automation.briefRevision > 1 {
                    Text(verbatim: String(format: String(localized: "version %@"), String(automation.briefRevision)))
                        .font(Typo.meta)
                        .foregroundStyle(Palette.textFaint)
                }
            }
            Text(verbatim: automation.brief)
                .messageStyle()
                .foregroundStyle(Palette.text)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: Metrics.radiusPanel, style: .continuous).fill(Palette.panel))
                .overlay(RoundedRectangle(cornerRadius: Metrics.radiusPanel, style: .continuous).strokeBorder(Palette.line, lineWidth: 1))
        }
    }

    // MARK: History

    private var lines: [AutomationPresentation.Line] { AutomationPresentation.lines(runs) }

    private var history: some View {
        VStack(alignment: .leading, spacing: 6) {
            PanelTitle("Runs") {
                AutomationResultStrip(runs: Array(runs.prefix(30)))
            }
            if runs.isEmpty {
                Text("No runs yet. Run now to see the first one.")
                    .font(Typo.body)
                    .foregroundStyle(Palette.textTertiary)
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: Metrics.radiusPanel, style: .continuous).fill(Palette.panel))
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(lines.enumerated()), id: \.element.id) { index, line in
                        if index > 0 { Hairline() }
                        switch line {
                        case .run(let run):
                            AutomationRunRow(run: run)
                        case .quiet(let stretch):
                            quietLine(stretch)
                        }
                    }
                }
                .background(RoundedRectangle(cornerRadius: Metrics.radiusPanel, style: .continuous).fill(Palette.panel))
                .overlay(RoundedRectangle(cornerRadius: Metrics.radiusPanel, style: .continuous).strokeBorder(Palette.line, lineWidth: 1))
                .animation(Motion.standard, value: runs.map(\.id))
            }
        }
    }

    @ViewBuilder private func quietLine(_ stretch: [AutomationRun]) -> some View {
        let key = stretch[0].id
        let open = expandedQuiet.contains(key)
        VStack(spacing: 0) {
            Button {
                withAnimation(Motion.expand) {
                    if open { expandedQuiet.remove(key) } else { expandedQuiet.insert(key) }
                }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .rotationEffect(.degrees(open ? 90 : 0))
                        .foregroundStyle(Palette.textFaint)
                    Text(verbatim: AutomationPresentation.quietSummary(stretch))
                        .font(Typo.body)
                        .foregroundStyle(Palette.textTertiary)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if open {
                ForEach(stretch) { run in
                    Hairline()
                    AutomationRunRow(run: run)
                        .padding(.leading, 14)
                }
            }
        }
    }

    private func seeFailures() { AutomationPresentation.seeFailures(of: automationID, model: model) }
}
