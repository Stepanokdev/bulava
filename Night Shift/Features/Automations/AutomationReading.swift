import SwiftUI

/// What the automations screens say, worked out once: the Mac's views draw it and the phone is sent
/// it (`MobileLink/LinkAutomations.swift`), so the two never offer different things about one run.
extension AutomationPresentation {

    // MARK: A run's buttons

    enum RunAction: Hashable {
        case start, skip, open, stop, changes, showCopy, merge, markHandled, discard, report, writingReport, evidence
    }

    static func actions(for run: AutomationRun, model: AppModel) -> [RunAction] {
        switch run.state {
        case .awaitingApproval, .awaitingAway: return [.start, .skip]
        case .preparing: return []
        case .running: return [.open, .stop]
        case .skipped: return []
        case .failed: return run.chatID == nil ? [] : [.open]
        case .finished:
            let writing = run.chatID.map { model.generatingChatReportIDs.contains($0) } ?? false
            // A written report, the one being written, or — for runs from before reports were
            // asked for — what was left, called by its name rather than "report".
            let report: [RunAction] = model.reportPage(for: run) != nil ? [.report]
                : writing ? [.writingReport]
                : model.evidenceOnlyFolder(for: run) != nil ? [.evidence] : []
            if run.result == .changes, run.handoff == .waiting {
                if model.runIsWorking(run) != nil { return [.open] }
                if run.workspaceID.flatMap({ model.automations.copy(id: $0) })?.isLive == true {
                    return [.changes, .merge] + report + [.showCopy, .open, .discard]
                }
                // The copy is gone — merged or cleaned up outside Bulava. He can still say it is
                // handled, or throw its branch away; neither needs the folder. This is what clears a
                // run that used to strand here with no button at all.
                return [.markHandled] + report + [.open, .discard]
            }
            if run.result == .needsYou { return [.open, .stop] }
            return report + (run.chatID == nil ? [] : [.open])
        }
    }

    /// Start a run that waits for his word, or for him to step away.
    static func start(_ run: AutomationRun, model: AppModel) {
        if run.state == .awaitingApproval { model.approveRun(run.id); return }
        model.automations.updateRun(run.id) { $0.state = .preparing }
        Task { await model.prepareAndStart(run.id) }
    }

    static func discardWarning(copyIsLive: Bool) -> String {
        copyIsLive
            ? String(localized: "The changes and their branch are deleted. Your folder is not touched.")
            : String(localized: "The run is marked thrown away, and its branch is removed if it is still in your repo. Your folder is not touched.")
    }

    // MARK: An automation in the list

    static func statusLine(_ automation: Automation, model: AppModel) -> String {
        if automation.pausedReason != nil, !automation.enabled {
            return String(localized: "Switched itself off")
        }
        if !automation.enabled { return String(localized: "Off") }
        if let next = model.nextRuns(of: automation, count: 1).first {
            return String(format: String(localized: "Next run %@"), Fmt.stamp(next))
        }
        if let error = automation.watch?.lastError, !error.isEmpty { return String(localized: "Could not check") }
        if let last = model.lastRun(of: automation.id) {
            let look = look(last, phase: last.chatID.map { model.directPhase(for: $0) })
            return "\(look.word) · \(Fmt.stamp(last.finishedAt ?? last.createdAt))"
        }
        if let checked = automation.watch?.lastCheckedAt {
            return String(format: String(localized: "Checked %@"), Fmt.stamp(checked))
        }
        return String(localized: "Not run yet")
    }

    static func statusWarns(_ automation: Automation) -> Bool {
        (!automation.enabled && automation.pausedReason != nil) || automation.watch?.lastError?.isEmpty == false
    }

    // MARK: The facts on its page

    struct Fact: Equatable {
        enum Tone: String { case neutral, attention, active }
        var symbol: String
        var text: String
        var detail: String?
        var tone: Tone = .neutral
    }

    static func facts(_ automation: Automation, model: AppModel) -> [Fact] {
        let project = model.projects.project(id: automation.projectID)
        let product = model.products.product(id: automation.productID)
        var names: [String] = []
        for name in [product?.name, project?.name].compactMap({ $0 }) where !names.contains(name) { names.append(name) }
        var out = [Fact(symbol: "folder", text: names.joined(separator: " · "), detail: project?.displayPath)]
        let start = automation.baseBranch.flatMap { $0.isEmpty ? nil : $0 } ?? String(localized: "the default branch")
        if automation.doesJob {
            out.append(Fact(symbol: "tray", text: String(localized: "Each run does the job in a folder of its own, with no git and nothing to merge")))
            let reads = (automation.readFolders ?? []).filter { !$0.isEmpty }
            if !reads.isEmpty {
                out.append(Fact(symbol: "eye", text: String(format: String(localized: "Reads %@"),
                                                            reads.map { ($0 as NSString).abbreviatingWithTildeInPath }.joined(separator: ", "))))
            }
            let tools = (automation.allowedTools ?? []).filter { !$0.isEmpty }
            if !tools.isEmpty {
                out.append(Fact(symbol: "puzzlepiece.extension",
                                text: String(format: String(localized: "May use %@ without asking"), tools.joined(separator: ", "))))
            }
        } else if automation.checksOnly {
            out.append(Fact(symbol: "checkmark.seal",
                            text: String(format: String(localized: "Each run checks %@ in a copy of its own and leaves nothing to merge"), start)))
        } else {
            out.append(Fact(symbol: "arrow.triangle.branch",
                            text: String(format: String(localized: "Each run starts from %@ in a copy of its own"), start)))
        }
        if automation.confirmFirst {
            out.append(Fact(symbol: "hand.raised", text: String(localized: "Asks you before each run")))
        }
        out.append(Fact(symbol: automation.reportsAfterRun ? "doc.text" : "bell.slash",
                        text: automation.reportsAfterRun
                            ? String(localized: "Writes a report after a run that did something")
                            : String(localized: "No report: you hear about it only when it fails or needs you")))
        let next = model.nextRuns(of: automation)
        if !next.isEmpty {
            out.append(Fact(symbol: "calendar", text: nextLine(next)))
        }
        if let watch = automation.watch {
            if let error = watch.lastError, !error.isEmpty {
                out.append(Fact(symbol: "exclamationmark.triangle", text: error, tone: .attention))
            } else if let checked = watch.lastCheckedAt {
                out.append(Fact(symbol: "eye", text: watch.baselined
                    ? String(format: String(localized: "Last looked %@"), Fmt.stamp(checked))
                    : String(localized: "Learning what is already there")))
            } else {
                out.append(Fact(symbol: "eye", text: String(localized: "Has not looked yet")))
            }
            if !watch.pending.isEmpty {
                out.append(Fact(symbol: "tray.full", text: Fmt.count("%lld found, gathering before a run", watch.pending.count),
                                tone: .active))
            }
        }
        return out
    }

    static func nextLine(_ next: [Date]) -> String {
        String(format: String(localized: "Next: %@"), next.map { Fmt.stamp($0) }.joined(separator: " · "))
    }

    // MARK: Its runs

    /// Runs as they are shown: each one that did or wants something on its own row, and every
    /// stretch of quiet ones — nothing new, skipped — folded into a single line.
    enum Line: Identifiable {
        case run(AutomationRun)
        case quiet([AutomationRun])
        var id: UUID {
            switch self {
            case .run(let r): r.id
            case .quiet(let rs): rs[0].id
            }
        }
    }

    static func lines(_ runs: [AutomationRun]) -> [Line] {
        var out: [Line] = []
        var stretch: [AutomationRun] = []
        func flush() {
            if stretch.count == 1 { out.append(.run(stretch[0])) }
            if stretch.count > 1 { out.append(.quiet(stretch)) }
            stretch = []
        }
        for run in runs {
            if run.isQuiet { stretch.append(run) } else { flush(); out.append(.run(run)) }
        }
        flush()
        return out
    }

    static func quietSummary(_ stretch: [AutomationRun]) -> String {
        let newest = stretch.first.map { Fmt.dayLabel($0.createdAt) } ?? ""
        let oldest = stretch.last.map { Fmt.dayLabel($0.createdAt) } ?? ""
        let skipped = stretch.filter { $0.state == .skipped }.count
        let quiet = stretch.count - skipped
        var parts: [String] = []
        if quiet > 0 { parts.append(Fmt.count("%lld runs with nothing new", quiet)) }
        if skipped > 0 { parts.append(Fmt.count("%lld skipped", skipped)) }
        return parts.joined(separator: ", ") + " · " + (oldest == newest ? newest : "\(oldest) – \(newest)")
    }

    /// Opening an automation's page is seeing what is on it: a failure listed there is no longer news.
    static func seeFailures(of automationID: UUID, model: AppModel) {
        for run in model.automations.runs(for: automationID) where run.state == .failed && !run.seen {
            model.markRunSeen(run.id)
        }
    }

    // MARK: Its state as a code

    /// The state behind `look`, for a screen that draws its own picture of it: the phone's.
    static func mark(_ run: AutomationRun, phase: DirectChatPhase?) -> (code: String, tone: String) {
        switch run.state {
        case .awaitingApproval: return ("asks", "attention")
        case .awaitingAway: return ("away", "neutral")
        case .preparing: return ("preparing", "active")
        case .running: return phase?.wantsAttention == true ? ("question", "attention") : ("running", "active")
        case .skipped: return ("skipped", "neutral")
        case .failed: return run.stoppedByHand ? ("stopped", "neutral") : ("failed", "problem")
        case .finished:
            switch run.result {
            case .changes?:
                switch run.handoff {
                case .merged?: return ("merged", "good")
                case .discarded?: return ("discarded", "neutral")
                default: return ("changes", "attention")
                }
            case .done?: return ("done", "good")
            case .noChange?: return ("nothing", "neutral")
            case .report?: return ("report", "good")
            case .unverified?: return ("unverified", "attention")
            case .needsYou?: return ("question", "attention")
            case .failed?: return ("failed", "problem")
            case nil: return ("finished", "neutral")
            }
        }
    }
}
