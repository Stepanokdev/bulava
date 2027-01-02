import Foundation

/// The automations on the phone: the list, one automation's page, its runs with their buttons, and
/// the form. Everything is worked out by the code the Mac's own screens use (`AutomationReading`,
/// `AutomationDraft`, the model's operations); this file only turns it into what travels.
extension MobileLink {

    func automations(_ op: String, _ args: LinkJSON?, session: LinkSession, model: AppModel) async -> Outcome {
        func bad(_ what: String) -> Outcome { .failure(LinkError(code: LinkErrorCode.badRequest, message: what)) }
        let gone = Outcome.failure(LinkError(code: LinkErrorCode.notFound,
                                             message: String(localized: "This automation is no longer on your Mac.")))
        switch op {
        case "automations.get":
            return .success(automationList(session: session, model: model))

        case "automation.get":
            guard let id = args?["id"]?.uuid else { return bad("id") }
            guard let automation = model.automations.automation(id: id) else { return gone }
            let page = automationPage(automation, session: session, model: model)
            // `seen` comes with a second reading: the first one has arrived, so he has the failures
            // on his screen. A page lost on the way marks nothing.
            if args?["seen"]?.bool == true { AutomationPresentation.seeFailures(of: id, model: model) }
            return .success(page)

        case "automation.set":
            guard let id = args?["id"]?.uuid, let on = args?["on"]?.bool else { return bad("id, on") }
            guard model.automations.automation(id: id) != nil else { return gone }
            model.setAutomationEnabled(id, on)
            return .success(LinkEmpty())

        case "automation.run":
            guard let id = args?["id"]?.uuid else { return bad("id") }
            guard let automation = model.automations.automation(id: id) else { return gone }
            // Pressed once, asked twice — the answer to the first was lost: it has started already.
            let occurrence = args?["requestID"]?.uuid.map { "manual:\($0.uuidString)" }
            if let occurrence, model.automations.hasRun(occurrence: occurrence, for: id) { return .success(LinkEmpty()) }
            // The Mac says a refusal in a toast nobody at the phone would see: it is said here.
            if let why = model.reasonNotToStart(automation, now: Date()) {
                return .failure(LinkError(code: LinkErrorCode.failed, message: why))
            }
            model.runAutomationNow(id, occurrence: occurrence)
            return .success(LinkEmpty())

        case "automation.delete":
            guard let id = args?["id"]?.uuid else { return bad("id") }
            // Asked again after a lost answer, it is already gone — which is what was wanted.
            guard model.automations.automation(id: id) != nil else { return .success(LinkEmpty()) }
            if let why = model.deleteAutomation(id) {
                return .failure(LinkError(code: LinkErrorCode.failed, message: why))
            }
            return .success(LinkEmpty())

        case "automation.form":
            let id = args?["id"]?.uuid
            if let id, model.automations.automation(id: id) == nil { return gone }
            if model.pipelineLibrary.isEmpty { await model.loadPipelineLibrary() }
            return .success(await automationForm(id, productID: args?["productID"]?.uuid, model: model))

        case "automation.next":
            guard let when = args?["when"]?.decoded(AutomationWhenDTO.self), when.valid else { return bad("when") }
            guard case .schedule(let schedule) = when.trigger(keeping: nil) else {
                return .success(AutomationNextDTO(line: nil))
            }
            let next = AutomationClock.next(schedule, after: Date(), count: 3)
            return .success(AutomationNextDTO(line: next.isEmpty ? nil : AutomationPresentation.nextLine(next)))

        case "automation.save":
            return await saveAutomation(args, model: model)

        default:
            return .failure(LinkError(code: LinkErrorCode.unknownOperation, message: op))
        }
    }

    // MARK: The list

    private func automationList(session: LinkSession, model: AppModel) -> AutomationsDTO {
        // Waiting ones on top, as the Mac's screen has them, whichever product they belong to.
        let waiting = model.automationRunsWantingHim.sorted { $0.createdAt > $1.createdAt }
            .map { runDTO($0, session: session, model: model) }
        let groups = model.products.sorted.compactMap { product -> AutomationGroupDTO? in
            let mine = model.automations.automations(for: product.id)
            guard !mine.isEmpty else { return nil }
            return AutomationGroupDTO(productID: product.id.uuidString, product: product.name,
                                      automations: mine.map { rowDTO($0, model: model) })
        }
        return AutomationsDTO(waiting: waiting, groups: groups, canCreate: !model.products.sorted.isEmpty)
    }

    private func rowDTO(_ a: Automation, model: AppModel) -> AutomationDTO {
        let runs = model.automations.runs(for: a.id)
        return AutomationDTO(
            id: a.id.uuidString, productID: a.productID.uuidString, name: a.name,
            line: AutomationPresentation.triggerLine(a.trigger),
            folder: model.projects.project(id: a.projectID)?.name,
            enabled: a.enabled, status: AutomationPresentation.statusLine(a, model: model),
            statusTone: AutomationPresentation.statusWarns(a) ? "attention" : "neutral",
            recent: runs.prefix(14).reversed().map { run in
                let phase = run.chatID.map { model.directPhase(for: $0) }
                let look = AutomationPresentation.look(run, phase: phase)
                return RunDotDTO(tone: AutomationPresentation.mark(run, phase: phase).tone, quiet: run.isQuiet,
                                 label: "\(look.word) · \(Fmt.stamp(run.finishedAt ?? run.createdAt))")
            },
            waiting: runs.filter(model.runWantsHim).count)
    }

    // MARK: One automation

    private func automationPage(_ a: Automation, session: LinkSession, model: AppModel) -> AutomationPageDTO {
        let lines = AutomationPresentation.lines(model.automations.runs(for: a.id))
        return AutomationPageDTO(
            automation: rowDTO(a, model: model),
            product: model.products.product(id: a.productID)?.name ?? "",
            paused: a.enabled ? nil : a.pausedReason,
            facts: AutomationPresentation.facts(a, model: model).map {
                FactDTO(icon: Self.factIcon($0.symbol), text: $0.text, detail: $0.detail, tone: $0.tone.rawValue)
            },
            brief: a.brief, revision: a.briefRevision,
            runs: lines.prefix(60).map { line in
                switch line {
                case .run(let run):
                    return RunLineDTO(quiet: nil, runs: [runDTO(run, session: session, model: model)])
                case .quiet(let stretch):
                    return RunLineDTO(quiet: AutomationPresentation.quietSummary(stretch),
                                      runs: stretch.prefix(60).map { runDTO($0, session: session, model: model) })
                }
            })
    }

    /// A picture's name for the phone: what the fact is about, never an SF Symbol it does not have.
    private static func factIcon(_ symbol: String) -> String {
        switch symbol {
        case "folder": "folder"
        case "tray", "tray.full": "tray"
        case "eye": "eye"
        case "puzzlepiece.extension": "tools"
        case "checkmark.seal": "check"
        case "arrow.triangle.branch": "branch"
        case "hand.raised": "ask"
        case "doc.text": "report"
        case "bell.slash": "quiet"
        case "calendar": "calendar"
        case "exclamationmark.triangle": "warning"
        default: "info"
        }
    }

    // MARK: A run

    func runDTO(_ run: AutomationRun, session: LinkSession, model: AppModel) -> AutomationRunDTO {
        let phase = run.chatID.map { model.directPhase(for: $0) }
        let mark = AutomationPresentation.mark(run, phase: phase)
        var buttons: [ActionDTO] = []
        var writing = false
        for action in AutomationPresentation.actions(for: run, model: model) {
            if action == .writingReport { writing = true }
            if let button = runButton(action, run: run, phase: phase, session: session, model: model) { buttons.append(button) }
        }
        return AutomationRunDTO(
            id: run.id.uuidString, automationID: run.automationID.uuidString,
            automation: model.automations.automation(id: run.automationID)?.name ?? "",
            state: StatusDTO(code: mark.code, label: AutomationPresentation.look(run, phase: phase).word,
                             tone: mark.tone, active: mark.tone == "active"),
            atMs: LinkCoding.ms(run.startedAt ?? run.createdAt),
            at: Fmt.stamp(run.startedAt ?? run.createdAt),
            reason: AutomationPresentation.reasonWord(run.reason), gist: AutomationPresentation.gist(run),
            chat: run.chatID.flatMap { model.conversations.chat(id: $0) }.map { LinkProjection.summary($0, model: model) },
            writingReport: writing ? true : nil, actions: buttons)
    }

    private func runButton(_ action: AutomationPresentation.RunAction, run: AutomationRun, phase: DirectChatPhase?,
                           session: LinkSession, model: AppModel) -> ActionDTO? {
        let runID = run.id
        /// A button that acts. Pressed, the run is read again: what it no longer offers is refused.
        func act(_ key: String, _ label: String, _ style: String, confirm: String? = nil,
                 _ work: @escaping @MainActor (AppModel, AutomationRun) async -> String?) -> ActionDTO {
            let id = "run.\(key):\(runID.uuidString)"
            session.extraActions[id] = { [weak model] _ in
                guard let model, let now = model.automations.run(id: runID),
                      AutomationPresentation.actions(for: now, model: model).contains(action) else {
                    return LinkProjection.staleError
                }
                return await work(model, now).map { LinkError(code: LinkErrorCode.failed, message: $0) }
            }
            return ActionDTO(id: id, label: label, style: style, kind: "invoke", confirm: confirm)
        }
        let copy = run.workspaceID.flatMap { model.automations.copy(id: $0) }
        switch action {
        case .start:
            return act("start", String(localized: "Start now"), "primary") { AutomationPresentation.start($1, model: $0); return nil }
        case .skip:
            return act("skip", String(localized: "Skip"), "secondary") { $0.skipRun($1.id); return nil }
        case .stop:
            return act("stop", String(localized: "Stop"), "secondary") { $0.stopRun($1.id); return nil }
        case .merge:
            return act("merge", String(format: String(localized: "Merge into %@"), copy?.baseRef ?? ""), "primary") {
                await $0.mergeRun($1.id)
            }
        case .markHandled:
            return act("handled", String(localized: "Done"), "primary") { await $0.markRunHandled($1.id) }
        case .discard:
            return act("discard", String(localized: "Discard changes"), "destructive",
                       confirm: AutomationPresentation.discardWarning(copyIsLive: copy?.isLive == true)) {
                await $0.discardRun($1.id)
            }
        case .open:
            guard let chatID = run.chatID, model.conversations.chat(id: chatID) != nil else { return nil }
            let asks = phase?.wantsAttention == true
            return ActionDTO(id: "run.open:\(runID.uuidString)",
                             label: asks ? String(localized: "Answer") : String(localized: "Open conversation"),
                             style: asks ? "primary" : "secondary", kind: "chat", target: chatID.uuidString)
        case .changes:
            guard let copy else { return nil }
            return LinkProjection.copyChanges(copy, label: String(localized: "Review changes"))
        case .report:
            guard let page = model.reportPage(for: run), page.pathExtension.lowercased() == "html" else { return nil }
            let target = "run.report:\(runID.uuidString)"
            session.addReport(target, LinkProjection.ReportTarget(
                task: nil, chatReportPath: page.path,
                title: run.chatID.flatMap { model.conversations.chat(id: $0)?.title }
                    ?? model.automations.automation(id: run.automationID)?.name ?? ""))
            return ActionDTO(id: target, label: String(localized: "Open report"),
                             style: run.result == .report ? "primary" : "secondary", kind: "report", target: target)
        case .showCopy, .evidence, .writingReport:
            // A folder in Finder is the Mac's; a report being written is a line, not a button.
            return nil
        }
    }

    // MARK: The form

    private func automationForm(_ id: UUID?, productID: UUID?, model: AppModel) async -> AutomationFormDTO {
        let existing = id.flatMap { model.automations.automation(id: $0) }
        var places: [AutomationPlaceDTO] = []
        for product in model.products.sorted {
            var folders: [AutomationFolderDTO] = []
            for projectID in product.allProjectIDs {
                guard let project = model.projects.project(id: projectID) else { continue }
                folders.append(AutomationFolderDTO(id: projectID.uuidString, name: project.name,
                                                   git: AutomationDoor.isInsideGit(project.path)))
            }
            guard !folders.isEmpty else { continue }
            places.append(AutomationPlaceDTO(productID: product.id.uuidString, name: product.name, folders: folders,
                                             folder: product.defaultProjectID?.uuidString))
        }
        let when = existing.map { AutomationWhenDTO($0.trigger) } ?? AutomationWhenDTO(kind: "daily", hour: 9)
        let asked = productID?.uuidString
        let product = existing?.productID.uuidString
            ?? places.first { $0.productID == asked }?.productID ?? places.first?.productID ?? ""
        return AutomationFormDTO(
            id: existing?.id.uuidString, productID: product,
            projectID: existing?.projectID.uuidString ?? places.first { $0.productID == product }.flatMap { $0.folder ?? $0.folders.first?.id } ?? "",
            name: existing?.name ?? "", brief: existing?.brief ?? "", revision: existing?.briefRevision ?? 0,
            when: when, whenOnMac: when == nil ? existing.map { AutomationPresentation.triggerLine($0.trigger) } : nil,
            mode: (existing?.workMode ?? .branch).rawValue, confirmFirst: existing?.confirmFirst ?? false,
            report: existing?.writesReport, places: places,
            weekOrder: AutomationPresentation.weekOrder,
            dayNames: (1...7).map(AutomationPresentation.shortDayName),
            pipeline: LinkProjection.automationPipelines(model, selected: existing?.pipelineID))
    }

    /// The form sent back. It goes through the Mac form's own draft, so what it would refuse is
    /// refused in the same words, and what the phone does not show — a branch, folders to read,
    /// services, a watch — stays as it was.
    private func saveAutomation(_ args: LinkJSON?, model: AppModel) async -> Outcome {
        func refused(_ why: String) -> Outcome { .failure(LinkError(code: LinkErrorCode.failed, message: why)) }
        guard let sent = args?.decoded(AutomationSaveDTO.self), let id = UUID(uuidString: sent.id),
              let productID = UUID(uuidString: sent.productID), let projectID = UUID(uuidString: sent.projectID),
              let mode = AutomationWorkMode(rawValue: sent.mode), sent.when?.valid != false else {
            return .failure(LinkError(code: LinkErrorCode.badRequest, message: "automation"))
        }
        let name = sent.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let brief = sent.brief.trimmingCharacters(in: .whitespacesAndNewlines)
        guard name.count <= AutomationDoor.maxName, brief.count <= AutomationDoor.maxBrief else {
            return refused(String(localized: "The name or the brief is too long."))
        }
        let current = model.automations.automation(id: id)
        if sent.new, current != nil {
            // The same request again after its answer was lost: it is made already.
            return .success(AutomationSavedDTO(id: id.uuidString))
        }
        if !sent.new, current == nil {
            return .failure(LinkError(code: LinkErrorCode.notFound,
                                      message: String(localized: "This automation is no longer on your Mac.")))
        }
        guard model.products.product(id: productID)?.allProjectIDs.contains(projectID) == true,
              let project = model.projects.project(id: projectID) else {
            return refused(String(localized: "Its folder is no longer connected to the product."))
        }
        if let current, sent.revision != current.briefRevision, brief != current.brief {
            // Its brief was changed meanwhile, from a chat or at the Mac: his text is not put over it.
            return .failure(LinkError(code: LinkErrorCode.conflict,
                                      message: String(localized: "The brief was changed while this form was open.")))
        }
        if let pipeline = sent.pipeline, !pipeline.isEmpty, pipeline != current?.pipelineID {
            guard let summary = model.pipelineSummary(pipeline), PipelineMenuItems.reason(summary) == nil else {
                return .failure(LinkProjection.staleError)
            }
        }

        var draft = current.map { AutomationDraft($0) } ?? AutomationDraft()
        draft.name = name
        draft.brief = brief
        draft.productID = productID
        draft.projectID = projectID
        draft.workMode = mode
        draft.confirmFirst = sent.confirmFirst
        draft.writesReport = sent.report
        draft.pipelineID = sent.pipeline.flatMap { $0.isEmpty ? nil : $0 }
        if let when = sent.when { draft.set(when.trigger(keeping: current?.trigger)) }
        draft.folderIsRepository = await WorkCopies.topLevel(of: project.path) != nil
        if current == nil {
            // What the Mac's form works out by itself when a folder is picked: the files a build
            // needs that git does not carry, and the services the brief names.
            let local = await WorkCopies.localConfigFiles(in: project.path)
            draft.found(localFiles: local, isNew: true)
            let paths = model.products.product(id: productID)?.allProjectIDs
                .compactMap { model.projects.project(id: $0)?.path } ?? []
            draft.knownTools = AutomationTools.known(projectPaths: paths)
            draft.suggestTools()
        }
        if let problem = draft.problem { return refused(problem) }
        guard var built = draft.automation() else { return refused(String(localized: "Could not save. Your changes are still here — try again.")) }

        if let current {
            // Looked at again after the waits above: it may have been deleted or changed.
            guard let now = model.automations.automation(id: id), now.briefRevision == current.briefRevision else {
                return .failure(LinkProjection.staleError)
            }
            guard model.editAutomation(id, to: built) else {
                return refused(String(localized: "Could not save. Your changes are still here — try again."))
            }
        } else if model.automations.automation(id: id) == nil {
            built.id = id
            // Not `createAutomation`: that one also takes the Mac's window to the new page.
            model.automations.add(built)
        }
        return .success(AutomationSavedDTO(id: id.uuidString))
    }
}

// MARK: - When, as the phone sets it

extension AutomationWhenDTO {
    /// Nil for a watch and an event: those are set up at the Mac.
    init?(_ trigger: AutomationTrigger) {
        switch trigger {
        case .manual: self.init(kind: "manual")
        case .watch, .event: return nil
        case .schedule(let s):
            self.init(kind: "daily", hour: s.hour, minute: s.minute, away: s.waitUntilAway)
            switch s.cadence {
            case .hourly(let n): kind = "hourly"; every = n
            case .daily: kind = "daily"
            case .weekdays: kind = "weekdays"
            case .weekly(let d): kind = "weekly"; days = d
            case .biweekly(let d, _): kind = "biweekly"; days = [d]
            case .monthly(let d): kind = "monthly"; monthDay = d
            }
        }
    }

    var valid: Bool {
        guard (0...23).contains(hour), (0...59).contains(minute) else { return false }
        switch kind {
        case "manual", "daily", "weekdays": return true
        case "hourly": return (1...12).contains(every)
        case "weekly": return !days.isEmpty && days.allSatisfy { (1...7).contains($0) }
        case "biweekly": return days.count == 1 && (1...7).contains(days[0])
        case "monthly": return (1...31).contains(monthDay)
        default: return false
        }
    }

    /// The trigger this is, keeping what the phone is not shown of the one it replaces: the time
    /// zone it was set in, and which of two weeks a fortnightly one falls on.
    func trigger(keeping old: AutomationTrigger?) -> AutomationTrigger {
        let was = old?.schedule
        let cadence: AutomationSchedule.Cadence
        switch kind {
        case "hourly": cadence = .hourly(every: every)
        case "weekdays": cadence = .weekdays
        case "weekly": cadence = .weekly(days: Array(Set(days)).sorted())
        case "biweekly":
            if case .biweekly(let day, let anchor)? = was?.cadence, day == days[0] { cadence = .biweekly(day: day, anchor: anchor) }
            else { cadence = .biweekly(day: days[0], anchor: Date()) }
        case "monthly": cadence = .monthly(day: monthDay)
        case "manual": return .manual
        default: cadence = .daily
        }
        return .schedule(AutomationSchedule(cadence: cadence, hour: hour, minute: minute,
                                            timeZoneID: was?.timeZoneID ?? TimeZone.current.identifier,
                                            waitUntilAway: away))
    }
}
