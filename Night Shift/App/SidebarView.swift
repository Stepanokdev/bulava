import SwiftUI

struct SidebarView: View {
    @Environment(AppModel.self) private var model
    @Environment(UpdateController.self) private var updates

    var body: some View {
        VStack(spacing: 0) {
            brand
            searchField
            destinations
            productList
            footer
        }
        .background(Palette.chrome)
    }

    // MARK: - Brand

    private var brand: some View {
        Button { model.openProducts() } label: {
            HStack(spacing: 10) {
                BrandMark()
                // Beside the name on the same baseline, not under it: this qualifies the product,
                // it is not a second line of chrome. Small and faint enough to read as a footnote
                // to the wordmark rather than as part of it.
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    HStack(spacing: 0) {
                        Text(verbatim: "bulava").foregroundStyle(Palette.text)
                        Text(verbatim: ".app").foregroundStyle(Palette.textFaint)
                    }
                    .brandStyle()
                    // Bulava Dev says so where the eye lands first: two windows that look the same
                    // and hold different data are how one gets mistaken for the other.
                    Text(verbatim: AppChannel.current.isDev ? "dev" : "beta")
                        .font(Typo.tag)
                        .tracking(0.4)
                        .foregroundStyle(AppChannel.current.isDev ? Palette.orange : Palette.textFaint)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(Palette.textFaint)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 7)
        }
        .buttonStyle(.row(selected: model.route == .products))
        .padding(.horizontal, 12)
        .padding(.top, 12)
        .padding(.bottom, 10)
        .help(AppChannel.current.isDev
              ? Text(verbatim: "Bulava Dev · \(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "")")
              : Text("All products"))
    }

    // MARK: - Search

    private var searchField: some View {
        Button { model.searchPresented = true } label: {
            HStack(spacing: 7) {
                Image(systemName: "magnifyingglass").font(.system(size: 11, weight: .medium))
                Text("Find a product or chat").font(Typo.caption)
                Spacer(minLength: 4)
                KeyHint(keys: "⌘K")
            }
            .foregroundStyle(Palette.textFaint)
            .padding(.horizontal, 9)
            .frame(height: 31)
            .background(
                RoundedRectangle(cornerRadius: Metrics.radiusControl, style: .continuous)
                    .fill(Palette.chromeSunken.opacity(0.6))
            )
            .overlay(
                RoundedRectangle(cornerRadius: Metrics.radiusControl, style: .continuous)
                    .strokeBorder(Palette.line, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 12)
        .padding(.bottom, 12)
    }

    // MARK: - Destinations

    private var destinations: some View {
        VStack(spacing: 1) {
            Button { model.openSkills() } label: {
                HStack(spacing: Rail.gap) {
                    Image(systemName: "sparkles")
                        .font(.system(size: 13, weight: .regular))
                        .foregroundStyle(model.route == .skills ? Palette.text : Palette.textSecondary)
                        .frame(width: Rail.glyph, height: Rail.glyph)
                    Text("Skills")
                        .font(model.route == .skills ? Typo.rowLabel.weight(.semibold) : Typo.rowLabel)
                        .foregroundStyle(Palette.text)
                        .lineLimit(1)
                    Spacer(minLength: 6)
                }
                .padding(.horizontal, Rail.inset)
                .frame(minHeight: 30)
            }
            .buttonStyle(.row(selected: model.route == .skills))
            .help(Text("Which skills this machine carries, and which ones each product uses (⇧⌘S)"))

            AutomationsDestination()

            PipelinesDestination()

            BrowserDestination()
        }
        .padding(.horizontal, 8)
        .padding(.bottom, 10)
    }

    // MARK: - Products

    /// The products and their chats: an AppKit table that reuses its rows and redraws only the rows
    /// that changed (`SidebarList`, `SidebarRows`). The SwiftUI groups it replaced redrew on every
    /// change of the model, a streaming answer included (23 Dec).
    private var productList: some View {
        SidebarList()
            .padding(.horizontal, 8)
    }

    // MARK: - Footer

    @ViewBuilder private var limits: some View {
        let claude = model.capacity.claude
        let codex = model.capacity.codex
        if claude.present || codex.present {
            if model.settings.limitsCollapsed {
                limitsFolded(claude: claude, codex: codex)
            } else {
                VStack(alignment: .leading, spacing: 13) {
                    limitsHeader
                    if claude.present { engine("Claude", claude) }
                    if codex.present { engine("Codex", codex) }
                }
                .padding(.horizontal, 12)
                .padding(.top, 10)
                .padding(.bottom, 4)
            }
        }
    }

    private var limitsHeader: some View {
        Button {
            withAnimation(Motion.hover) { model.settings.limitsCollapsed = true }
        } label: {
            HStack(spacing: 5) {
                Text("Limits")
                    .font(Typo.panelMeta)
                    .foregroundStyle(Palette.textFaint)
                Spacer(minLength: 0)
                Image(systemName: "chevron.up")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(Palette.textFaint)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(Text("Fold the limits"))
    }

    @ViewBuilder private func limitsFolded(claude: UsageSnapshot, codex: UsageSnapshot) -> some View {
        Button {
            withAnimation(Motion.hover) { model.settings.limitsCollapsed = false }
        } label: {
            HStack(spacing: 8) {
                if claude.present { foldedEngine("Claude", claude) }
                if claude.present, codex.present {
                    Text(verbatim: "·").font(Typo.panelMeta).foregroundStyle(Palette.textFaint)
                }
                if codex.present { foldedEngine("Codex", codex) }
                Spacer(minLength: 0)
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(Palette.textFaint)
            }
            .padding(.horizontal, 12)
            .padding(.top, 9)
            .padding(.bottom, 3)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(Text("Show the limits"))
    }

    @ViewBuilder private func foldedEngine(_ name: String, _ usage: UsageSnapshot) -> some View {
        HStack(spacing: 4) {
            Text(name)
                .font(Typo.panelMeta)
                .foregroundStyle(Palette.textSecondary)
            if let used = tightest(usage) {
                let tint = switch UsagePressure(usedPercent: Double(used)) {
                case .comfortable: Palette.text
                case .tight:       Palette.orange
                case .nearlyOut:   Palette.red
                }

                Text(verbatim: "\(used)%")
                    .font(Typo.panelMeta.weight(.semibold))
                    .foregroundStyle(tint)
            } else {
                Text(verbatim: "—")
                    .font(Typo.panelMeta)
                    .foregroundStyle(Palette.textFaint)
            }
        }
        .lineLimit(1)
        .fixedSize()
    }

    private func tightest(_ usage: UsageSnapshot) -> Int? { usage.tightestShown() }

    @ViewBuilder private func engine(_ name: String, _ usage: UsageSnapshot) -> some View {
        let stale = usage.isStale()
        let five = window(usage.fiveHour, minutes: 300)
        let seven = usage.sevenDay.flatMap { window($0, minutes: 10080) }
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 6) {
                Text(name)
                    .font(Typo.panelRow)
                    .foregroundStyle(Palette.text)
                Spacer(minLength: 0)
                if stale, let taken = usage.updatedAt {
                    Text(Fmt.ago(taken))
                        .font(Typo.panelMeta)
                        .foregroundStyle(Palette.textFaint)
                        .lineLimit(1)
                }
            }
            if let five { meter(String(localized: "Session"), five, stale: stale) }
            if let seven { meter(String(localized: "Weekly"), seven, stale: stale) }
            if five == nil, seven == nil {
                Text("Not known yet — it fills in when something runs")
                    .font(Typo.panelMeta)
                    .foregroundStyle(Palette.textFaint)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder private func meter(_ label: String, _ w: (used: Int, reset: String?, pace: LimitPace?),
                                    stale: Bool) -> some View {
        let pressure = UsagePressure(usedPercent: Double(w.used))
        let tint = switch pressure {
        case .comfortable: Palette.accent
        case .tight:       Palette.orange
        case .nearlyOut:   Palette.red
        }
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 4) {
                Text(label)
                    .font(Typo.panelMeta)
                    .foregroundStyle(Palette.textSecondary)
                Spacer(minLength: 4)
                Text(String(format: String(localized: "%lld%% used"), w.used))
                    .font(Typo.panelMeta.weight(.semibold))

                    .foregroundStyle(pressure == .comfortable ? Palette.text : tint)
                    .lineLimit(1)
                    .fixedSize()
            }
            HStack(spacing: 8) {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Palette.track)
                        Capsule()
                            .fill(tint)
                            .frame(width: max(2, geo.size.width * CGFloat(w.used) / 100))
                        // Where an even pace would stand by now.
                        if let pace = w.pace {
                            Capsule()
                                .fill(Palette.text)
                                .frame(width: 2, height: 9)
                                .offset(x: max(0, min(geo.size.width - 2, geo.size.width * CGFloat(pace.elapsed) / 100 - 1)))
                        }
                    }
                }
                .frame(height: 4)
                .opacity(stale ? 0.45 : 1)
                HStack(spacing: 2.5) {
                    if w.reset != nil {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 8, weight: .semibold))
                        Text(w.reset ?? "")
                            .font(Typo.panelMeta)
                            .lineLimit(1)
                    }
                }
                .foregroundStyle(Palette.textFaint)
                .frame(width: 62, alignment: .trailing)
                .help(w.reset.map { Text(String(format: String(localized: "resets in %@"), $0)) }
                    ?? Text(verbatim: ""))
            }
            if let pace = w.pace, !stale {
                Text(pace.words)
                    .font(Typo.panelMeta)
                    .foregroundStyle(pace.key == "ahead" ? Palette.orange : Palette.textFaint)
                    .lineLimit(1)
                    .help(Text(String(format: String(localized: "The tick shows where an even pace would be: %lld%% of the window has passed."), pace.elapsed)))
            }
        }
    }

    private func window(_ w: UsageWindow?, minutes: Double) -> (used: Int, reset: String?, pace: LimitPace?)? {
        guard let w, let used = w.shownPercent() else { return nil }
        return (used: used, reset: Fmt.resetsCompact(w.resetsAt),
                pace: LimitPace(used: used, resetsAt: w.resetsAt, windowMinutes: minutes))
    }

    private var footer: some View {
        VStack(spacing: 0) {
            Hairline()
            updateRow
            limits
            HStack(spacing: 9) {
                if model.activeInstances.isEmpty {
                    StatusDot(color: Palette.textFaint, size: 6)
                } else {
                    PulseDot(color: Palette.green, size: 7)
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text(model.activeInstances.isEmpty
                         ? String(localized: "Night Shift is idle")
                         : String(localized: "Night Shift is working"))
                        .font(Typo.panelRow)
                        .foregroundStyle(Palette.text)
                    Text(shiftSummary)
                        .font(Typo.panelMeta)
                        .foregroundStyle(Palette.textFaint)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                SettingsLink {
                    Image(systemName: "gearshape")
                }
                .buttonStyle(.icon(size: 26, glyph: 13))
                .help(Text("Settings (⌘,)"))
                .accessibilityIdentifier("open.settings")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
        }
    }

    /// Only here when there is genuinely a new version. A button that does nothing most of the
    /// time teaches people to ignore that corner of the window.
    @ViewBuilder private var updateRow: some View {
        if let version = updates.availableVersion {
            Button { updates.checkForUpdates() } label: {
                HStack(spacing: 8) {
                    Image(systemName: "arrow.down.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(Palette.accentEmphasis)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(String(format: String(localized: "Bulava %@ is available"), version))
                            .font(Typo.panelRow)
                            .foregroundStyle(Palette.text)
                            .lineLimit(1)
                        // Two lines, because one does not hold it at any sidebar width: the
                        // sentence was arriving as "Update and restart — the run that…", which
                        // cuts off exactly the half that says it is safe to press.
                        Text("Update and restart — a run in progress survives it")
                            .font(Typo.panelMeta)
                            .foregroundStyle(Palette.textFaint)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .background(Palette.accentEmphasis.opacity(0.10))
            Hairline()
        }
    }

    private var shiftSummary: String {
        let running = model.activeInstances.count
        var parts: [String] = []
        if running > 0 {
            parts.append(String(format: String(localized: "%lld running"), running))
        }
        if parts.isEmpty { return String(localized: "Nothing in flight") }
        return parts.joined(separator: " · ")
    }
}

// MARK: - Brand mark

struct BrandMark: View {
    var size: CGFloat = 24

    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.3, style: .continuous)
            .fill(Palette.brandField)
            .frame(width: size, height: size)
            .overlay(
                BulavaMark()
                    .fill(Palette.brandLime)
                    .frame(height: size * 0.6)
                    .padding(.bottom, size * 0.02)
            )
    }
}

struct BulavaMark: Shape {
    nonisolated func path(in rect: CGRect) -> Path { Path(BulavaGlyph.cgPath(in: rect)) }
}

// MARK: - The rail

/// The sidebar's horizontal measures, shared with the AppKit rows (`SidebarCells`).
enum Rail {
    static let inset: CGFloat = 9
    static let glyph: CGFloat = 18
    static let gap: CGFloat = 9
    static var text: CGFloat { inset + glyph + gap }

    static let controls: CGFloat = 48
}

// MARK: - Automations

/// The way into automations, with the number of runs waiting for him — changes to merge, a
/// question, a failure, a run asking to start. Nothing waiting, no number: a quiet week is quiet.
private struct AutomationsDestination: View {
    @Environment(AppModel.self) private var model

    private var selected: Bool {
        switch model.route {
        case .automations, .automation: true
        default: false
        }
    }

    var body: some View {
        let waiting = model.automationRunsWantingHim.count
        Button { model.openAutomations() } label: {
            HStack(spacing: Rail.gap) {
                Image(systemName: "clock.arrow.2.circlepath")
                    .font(.system(size: 13, weight: .regular))
                    .foregroundStyle(selected ? Palette.text : Palette.textSecondary)
                    .frame(width: Rail.glyph, height: Rail.glyph)
                Text("Automations")
                    .font(selected ? Typo.rowLabel.weight(.semibold) : Typo.rowLabel)
                    .foregroundStyle(Palette.text)
                    .lineLimit(1)
                Spacer(minLength: 6)
                if waiting > 0 {
                    CountBadge(count: waiting, accented: true)
                        .transition(.scale.combined(with: .opacity))
                }
            }
            .padding(.horizontal, Rail.inset)
            .frame(minHeight: 30)
            .animation(Motion.standard, value: waiting)
        }
        .buttonStyle(.row(selected: selected))
        .help(Text("Jobs Bulava runs by itself — on a schedule, when something changes, or when something happens on this Mac (⇧⌘A)"))
    }
}

// MARK: - Pipelines

/// The way into the pipelines: what a message goes through before and after the worker has it.
private struct PipelinesDestination: View {
    @Environment(AppModel.self) private var model

    private var selected: Bool {
        switch model.route {
        case .pipelines, .pipeline: true
        default: false
        }
    }

    var body: some View {
        Button { model.openPipelines() } label: {
            HStack(spacing: Rail.gap) {
                Image(systemName: "point.3.connected.trianglepath.dotted")
                    .font(.system(size: 13, weight: .regular))
                    .foregroundStyle(selected ? Palette.text : Palette.textSecondary)
                    .frame(width: Rail.glyph, height: Rail.glyph)
                Text("Pipelines")
                    .font(selected ? Typo.rowLabel.weight(.semibold) : Typo.rowLabel)
                    .foregroundStyle(Palette.text)
                    .lineLimit(1)
                Spacer(minLength: 6)
            }
            .padding(.horizontal, Rail.inset)
            .frame(minHeight: 30)
        }
        .buttonStyle(.row(selected: selected))
        .help(Text("What a message goes through: who prepares it, who does the work, what checks it"))
    }
}

// MARK: - Browser

/// The way into Bulava's own browser: its state, the sites he signed in to, and whether runs may
/// use it while he is away. A dot shows when a run has it right now or one is waiting to sign in.
private struct BrowserDestination: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let busy = model.browser.enabled && model.browser.mode == .working
        Button { model.openBrowser() } label: {
            HStack(spacing: Rail.gap) {
                Image(systemName: "globe")
                    .font(.system(size: 13, weight: .regular))
                    .foregroundStyle(model.route == .browser ? Palette.text : Palette.textSecondary)
                    .frame(width: Rail.glyph, height: Rail.glyph)
                Text("Browser")
                    .font(model.route == .browser ? Typo.rowLabel.weight(.semibold) : Typo.rowLabel)
                    .foregroundStyle(Palette.text)
                    .lineLimit(1)
                Spacer(minLength: 6)
                if busy {
                    PulseDot(color: Palette.green, size: 6)
                        .transition(.scale.combined(with: .opacity))
                }
            }
            .padding(.horizontal, Rail.inset)
            .frame(minHeight: 30)
            .animation(Motion.standard, value: busy)
        }
        .buttonStyle(.row(selected: model.route == .browser))
        .help(Text("Bulava's own Chrome: the sites you signed in to, and which runs may use them while you are away"))
    }
}
