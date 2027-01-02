import Foundation

/// A chat's run and its place, as the phone is sent them. The words and the rules are the Mac's own
/// (`RunGraphView`, `WorkCopyBar`).
extension RunNodeState {
    var code: String {
        switch self {
        case .queued: "queued"
        case .running: "running"
        case .delivered: "delivered"
        case .done: "done"
        case .verified: "verified"
        case .failed: "failed"
        case .retrying: "retrying"
        case .waiting: "waiting"
        case .skipped: "skipped"
        case .unavailable: "unavailable"
        case .cancelled: "cancelled"
        case .parked: "parked"
        }
    }

    /// The same families `tint` has.
    var tone: String {
        switch self {
        case .queued, .skipped, .cancelled, .unavailable: "neutral"
        case .running, .delivered: "active"
        case .done, .verified: "good"
        case .failed: "problem"
        case .retrying, .waiting, .parked: "attention"
        }
    }
}

extension RunOverall {
    var tone: String {
        switch self {
        case .finished: "good"
        case .failed: "problem"
        case .waitingForYou, .waitingForCodex, .waitingForLimit, .returned: "attention"
        case .cancelled, .notStarted: "neutral"
        case .preparing, .working, .checking: "active"
        }
    }
}

extension LinkProjection {

    static func run(_ chatID: UUID, model: AppModel) -> ChatRunDTO? {
        guard let run = model.chatRuns[chatID], let doc = run.document else { return nil }
        let phase = model.directPhase(for: chatID)
        // The journal says it is going, but nothing is driving it now.
        let stalled = run.graph.isLive && !phase.isActive
        let overall = run.graph.overall
        let stops = doc.rows().map { row -> RunStopDTO in
            let nodes = row.compactMap(doc.node)
            let state = RunNodeState.combined(nodes.map { run.graph.status($0.id).state })
            return RunStopDTO(state: state.code, tone: state.tone, steps: nodes.map { node in
                let status = run.graph.status(node.id)
                var round: String?
                if let r = status.round, let max = status.max, max > 0 { round = String(localized: "round \(r) of \(max)") }
                return RunStepDTO(id: node.id, title: RunNodeNaming.title(node, in: doc, registry: model.pipelineRegistry),
                                  state: status.state.code, label: status.state.label, tone: status.state.tone,
                                  round: round, note: RunGraphView.shownNote(status))
            })
        }
        return ChatRunDTO(
            pipeline: run.graph.pipeline.map(model.pipelineName),
            sentence: stalled ? String(localized: "Not running now") : overall.sentence,
            detail: stalled ? String(localized: "It stopped at the step below. Send a message to carry on.")
                : overall.detail.flatMap { $0.isEmpty ? nil : $0 },
            tone: stalled ? "neutral" : overall.tone, live: run.graph.isLive && !stalled,
            strip: run.showsStrip(phase), current: run.current(registry: model.pipelineRegistry)?.title,
            startedAtMs: run.graph.startedAt.map(LinkCoding.ms), lastAtMs: run.graph.lastEventAt.map(LinkCoding.ms),
            stops: stops)
    }

    static func place(_ chat: Chat, model: AppModel) -> ChatPlaceDTO? {
        guard chat.isAutomationRun || chat.workCopyID != nil else { return nil }
        let copy = chat.workCopyID.flatMap { model.automations.copy(id: $0) }
        let automation = chat.automationRunID.flatMap { model.automations.run(id: $0) }
            .flatMap { model.automations.automation(id: $0.automationID) }
        return ChatPlaceDTO(
            automationID: automation?.id.uuidString,
            title: automation.map { String(format: String(localized: "A run of “%@”"), $0.name) },
            line: WorkCopyBar.placeLine(copy, status: nil),
            changes: copy?.isLive == true ? copyChanges(copy!, label: String(localized: "Changes")) : nil)
    }

    /// What a copy holds, read through `context.diff` like any other change.
    static func copyChanges(_ copy: WorkCopy, label: String) -> ActionDTO {
        let ref = copyRef + copy.id.uuidString
        return ActionDTO(id: ref, label: label, style: "secondary", kind: "diff", target: ref)
    }

    static let copyRef = "copy:"

    // MARK: Pipelines

    /// What this chat's messages go through. Nil for a quick chat, which goes through none, and until
    /// the library is read.
    static func chatPipelines(_ model: AppModel, chatID: UUID?) -> OptionGroupDTO? {
        guard !model.isQuickChat(chatID), !model.pipelineLibrary.isEmpty else { return nil }
        return OptionGroupDTO(id: "pipeline", title: String(localized: "Pipeline"), options: pipelineOptions(model),
                              selected: model.pipelineID(forChat: chatID), kind: "pipeline")
    }

    static func automationPipelines(_ model: AppModel, selected: String?) -> OptionGroupDTO? {
        guard !model.pipelineLibrary.isEmpty else { return nil }
        let usual = OptionDTO(id: "", label: String(localized: "As in chats — \(model.pipelineName(model.pipelineID(forChat: nil)))"), detail: nil)
        return OptionGroupDTO(id: "pipeline", title: String(localized: "Pipeline"), options: [usual] + pipelineOptions(model),
                              selected: selected ?? "", kind: "pipeline")
    }

    private static func pipelineOptions(_ model: AppModel) -> [OptionDTO] {
        let library = model.pipelineLibrary
        return (library.filter(\.isBuiltin) + library.filter { !$0.isBuiltin }).map { s in
            OptionDTO(id: s.id, label: s.displayName,
                      detail: (s.guarantees ?? []).isEmpty ? nil : s.guarantees!.map(\.t.local).joined(separator: " · "),
                      section: s.isBuiltin ? String(localized: "Built in") : String(localized: "Yours"),
                      disabledReason: PipelineMenuItems.reason(s))
        }
    }
}
