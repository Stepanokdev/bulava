import AppKit
import SwiftUI

@MainActor
enum SidebarMetrics {
    static let rowGap: CGFloat = 1

    static func height(of row: SidebarRow) -> CGFloat {
        contentHeight(SidebarCellKind(row.kind)) + (row.endsGroup ? 8 : 0)
    }

    fileprivate static func contentHeight(_ kind: SidebarCellKind) -> CGFloat {
        switch kind {
        case .product: 30
        case .chat, .agentChat, .run, .archived: 28
        default: 26
        }
    }
}

@MainActor
enum SidebarCells {
    static func make(_ kind: SidebarCellKind) -> SidebarRowView {
        SidebarCell(kind: kind)
    }
}

private enum SidebarFont {
    // Typo.body and Typo.rowLabel (Design/Typography.swift), as AppKit fonts.
    static let body = NSFont.systemFont(ofSize: 13, weight: .regular)
    static let digits = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .regular)
    static let row = NSFont.systemFont(ofSize: 13, weight: .medium)
    static let selectedRow = NSFont.systemFont(ofSize: 13, weight: .semibold)
}

private func symbol(_ name: String, _ size: CGFloat,
                    _ weight: NSFont.Weight = .regular) -> NSImage? {
    NSImage(systemSymbolName: name, accessibilityDescription: nil)?
        .withSymbolConfiguration(.init(pointSize: size, weight: weight, scale: .medium))
}

private final class SidebarButton: NSButton {
    var invoke: (() -> Void)?
    var contextMenu: (() -> NSMenu?)?
    var hoverChanged: (() -> Void)?
    var selected = false
    var hoverFill = true
    var hoverInk = true
    private(set) var hovering = false

    lazy var art: NSImageView = {
        let view = NSImageView()
        view.imageScaling = .scaleNone
        view.setAccessibilityElement(false)
        addSubview(view)
        return view
    }()

    private var tracking: NSTrackingArea?
    private var tint: NSColor?

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = Metrics.radiusControl
        layer?.cornerCurve = .continuous
        setButtonType(.momentaryChange)
        isBordered = false
        isTransparent = true
        // NSButton's own "Button" title is never drawn here (transparent), but it is what
        // VoiceOver and the accessibility tree read first: the label alone names the row.
        title = ""
        target = self
        action = #selector(activate(_:))
        setAccessibilityRole(.button)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configureIcon(_ image: NSImage?, tint: Color?, help: String) {
        art.image = image
        self.tint = tint.map { NSColor($0) }
        if tint == nil { art.contentTintColor = nil }
        toolTip = help
        setAccessibilityLabel(help)
        paint()
    }

    // All artwork inside the button shares its hit area and accessibility element.
    override func hitTest(_ point: NSPoint) -> NSView? {
        super.hitTest(point) == nil ? nil : self
    }

    override func menu(for event: NSEvent) -> NSMenu? { contextMenu?() }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        // The area follows the visible part by itself. Made anew on every scroll, it took with it the
        // exit it owed, and the row stayed lit after the pointer had left it.
        guard tracking == nil else { return }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .inVisibleRect, .activeAlways],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) { setHover(isEnabled, animated: true) }
    override func mouseExited(with event: NSEvent) { setHover(false, animated: true) }

    /// TestDrive: the pointer over the row, as a person's would be (synthesized mouse moves do not
    /// reach tracking areas).
    func driveHover(_ on: Bool) { setHover(on && isEnabled, animated: false) }

    private var listIsScrolling: Bool {
        var view = superview
        while let up = view {
            if let table = up as? SidebarTableView { return table.scrolling }
            view = up.superview
        }
        return false
    }

    func resetHover() {
        setHover(false, animated: false)
        layer?.removeAnimation(forKey: "sidebar.hover")
    }

    func syncHover() {
        guard let window, window.isVisible, !isHiddenOrHasHiddenAncestor else { return }
        let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        setHover(isEnabled && visibleRect.contains(point), animated: false)
    }

    private func setHover(_ value: Bool, animated: Bool) {
        // Rows running under a still pointer are not pointed at.
        let value = value && !listIsScrolling
        guard hovering != value else { return }
        hovering = value
        paint(animated: animated)
        hoverChanged?()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        paint()
    }

    func paint(animated: Bool = false) {
        guard let layer else { return }
        let prior = layer.presentation()?.backgroundColor ?? layer.backgroundColor
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let fill: NSColor = selected ? NSColor(Palette.selected)
                : (hovering && hoverFill ? NSColor(Palette.hover) : .clear)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.backgroundColor = fill.cgColor
            layer.borderColor = selected ? NSColor(Palette.selectedBorder).cgColor : nil
            layer.borderWidth = selected ? Metrics.hairline : 0
            CATransaction.commit()
        }

        if let tint { art.contentTintColor = hovering && hoverInk ? NSColor(Palette.text) : tint }
        layer.removeAnimation(forKey: "sidebar.hover")
        if animated, hoverFill, !selected, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let fade = CABasicAnimation(keyPath: "backgroundColor")
            fade.fromValue = prior ?? NSColor.clear.cgColor
            fade.duration = 0.15
            fade.timingFunction = CAMediaTimingFunction(controlPoints: 0.25, 0.46, 0.45, 0.94)
            layer.add(fade, forKey: "sidebar.hover")
        }
    }

    @objc private func activate(_ sender: NSButton) { invoke?() }
}

private final class SidebarStatusView: NSView {
    private let dot = CALayer()
    private let halo = CALayer()
    private let ring = CALayer()
    private(set) var mark = SidebarMark.none

    var markWidth: CGFloat {
        switch mark {
        case .working: 6
        case .waiting, .failed: 12
        default: 0
        }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        setAccessibilityElement(false)
        halo.frame = CGRect(x: 0, y: 0, width: 12, height: 12)
        halo.cornerRadius = 6
        dot.frame = CGRect(x: 3, y: 3, width: 6, height: 6)
        dot.cornerRadius = 3
        ring.frame = dot.frame
        ring.cornerRadius = 3
        ring.borderWidth = 1.5
        ring.opacity = 0.5
        ring.isHidden = true
        layer?.addSublayer(halo)
        layer?.addSublayer(ring)
        layer?.addSublayer(dot)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(_ mark: SidebarMark) {
        stopPulse()
        self.mark = mark
        paint()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        paint()
    }

    private func paint() {
        let color: Color = switch mark {
        case .failed: Palette.red
        case .waiting: Palette.orange
        default: Palette.green
        }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let ink = NSColor(color)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            dot.backgroundColor = ink.cgColor
            halo.backgroundColor = ink.withAlphaComponent(0.16).cgColor
            halo.isHidden = mark != .failed && mark != .waiting
            ring.borderColor = ink.cgColor
            CATransaction.commit()
        }
    }

    func updatePulse() {
        guard mark == .working, window != nil, !isHiddenOrHasHiddenAncestor,
              !visibleRect.isEmpty, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            stopPulse()
            return
        }
        guard ring.animation(forKey: "sidebar.pulse") == nil else { return }

        let scale = CABasicAnimation(keyPath: "transform.scale")
        scale.fromValue = 1
        scale.toValue = 2.4
        scale.duration = 1
        let opacity = CABasicAnimation(keyPath: "opacity")
        opacity.fromValue = 0.5
        opacity.toValue = 0
        opacity.duration = 1
        let pulse = CAAnimationGroup()
        pulse.animations = [scale, opacity]
        pulse.duration = 1
        pulse.repeatCount = .infinity
        pulse.timingFunction = CAMediaTimingFunction(controlPoints: 0.45, 0, 0.55, 1)
        ring.isHidden = false
        ring.add(pulse, forKey: "sidebar.pulse")
    }

    func stopPulse() {
        ring.isHidden = true
        ring.removeAnimation(forKey: "sidebar.pulse")
    }
}

/// What a menu item does, kept on the item (`representedObject`).
private final class SidebarMenuAction: NSObject {
    let invoke: () -> Void
    init(_ invoke: @escaping () -> Void) { self.invoke = invoke }
}

private final class SidebarCell: NSTableCellView, SidebarRowView, SidebarDriven, NSPopoverDelegate {
    // The borderless text cell draws with two points of inset on each side.
    private static let textFieldPadding: CGFloat = 4

    private let kind: SidebarCellKind
    private let primary = SidebarButton(frame: .zero)
    private let label = NSTextField(labelWithString: "")
    private lazy var count = NSTextField(labelWithString: "")
    private lazy var glyph = NSImageView()
    private lazy var pin = NSImageView()
    private lazy var status = SidebarStatusView(frame: .zero)
    private lazy var leading = SidebarButton(frame: .zero)
    private lazy var first = SidebarButton(frame: .zero)
    private lazy var second = SidebarButton(frame: .zero)
    private var mark = SidebarMark.none
    private var pinned = false
    private var needsHoverSync = false
    private var popover: NSPopover?
    private weak var activeMenu: NSMenu?
    private var makeMenu: (() -> NSMenu)?

    override var isFlipped: Bool { true }

    private var hasHoverControls: Bool { kind == .product || kind == .chat || kind == .agentChat }
    private var hasStatus: Bool { hasHoverControls || kind == .run || kind == .runsHeader || kind == .agentHeader }
    private var buttons: [SidebarButton] {
        switch kind {
        case .product: [primary, leading, first, second]
        case .chat: [primary, first, second]
        case .agentChat: [primary, second]
        case .productsHeader: [primary, first]
        default: [primary]
        }
    }

    init(kind: SidebarCellKind) {
        self.kind = kind
        super.init(frame: .zero)
        wantsLayer = true
        addSubview(primary)
        label.lineBreakMode = .byTruncatingTail
        label.usesSingleLineMode = true
        label.setAccessibilityElement(false)
        primary.addSubview(label)

        switch kind {
        case .productsHeader, .agentHeader, .runsHeader, .archivesHeader, .agentChat, .run:
            primary.addSubview(glyph)
            glyph.imageScaling = .scaleNone
            glyph.setAccessibilityElement(false)
        default: break
        }
        switch kind {
        case .agentHeader, .runsHeader, .archivesHeader:
            primary.addSubview(count)
            count.setAccessibilityElement(false)
            count.font = SidebarFont.digits
            count.textColor = NSColor(Palette.textFaint)
        default: break
        }
        if hasStatus { primary.addSubview(status) }
        if hasHoverControls {
            primary.addSubview(pin)
            pin.image = symbol("pin.fill", 8)
            pin.imageScaling = .scaleNone
            pin.contentTintColor = NSColor(Palette.textFaint)
            pin.setAccessibilityElement(false)
            primary.hoverChanged = { [weak self] in self?.updateTrailing() }
            addSubview(second)
        }
        if kind == .product {
            leading.hoverFill = false
            leading.hoverInk = false
            leading.layer?.cornerRadius = Rail.glyph * 0.28
            leading.layer?.masksToBounds = true
            first.hoverFill = false
            first.hoverInk = false
            addSubview(leading)
        }
        if kind == .product || kind == .chat || kind == .productsHeader { addSubview(first) }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(_ row: SidebarRow, actions: SidebarActions) {
        closeTransientUI()
        makeMenu = nil
        for button in buttons {
            button.invoke = nil
            button.contextMenu = nil
            button.resetHover()
        }
        primary.selected = false
        primary.isEnabled = true
        primary.toolTip = nil
        label.font = SidebarFont.body
        label.textColor = NSColor(Palette.textFaint)
        mark = .none
        pinned = false

        switch row.kind {
        case .productsHeader(let collapsed):
            label.stringValue = String(localized: "Products")
            label.font = SidebarFont.row
            glyph.image = symbol(collapsed ? "chevron.right" : "chevron.down", 8, .bold)
            glyph.contentTintColor = NSColor(Palette.textFaint)
            primary.invoke = actions.toggleProducts
            first.configureIcon(symbol("plus", 12), tint: Palette.textFaint,
                                help: String(localized: "Add a product (⇧⌘N)"))
            first.invoke = { actions.newProduct() }

        case .product(let line):
            label.stringValue = line.name
            label.font = line.selected ? SidebarFont.selectedRow : SidebarFont.row
            label.textColor = NSColor(Palette.text)
            primary.selected = line.highlighted
            primary.invoke = { actions.openProduct(line.id) }
            mark = line.mark
            let image = actions.icon(for: line.id)
            leading.configureIcon(image ?? symbol("folder", Rail.glyph * 0.7),
                                  tint: image == nil ? (line.selected ? Palette.accentEmphasis : Palette.textFaint) : nil,
                                  help: String(localized: "Choose an icon from this product's folders"))
            leading.art.imageScaling = image == nil ? .scaleNone : .scaleProportionallyUpOrDown
            leading.invoke = { [weak self] in self?.showIconPicker(for: line.id, actions: actions) }
            first.configureIcon(symbol("ellipsis", 11, .semibold), tint: Palette.textSecondary,
                                help: String(localized: "Product actions"))
            first.invoke = { [weak self] in self?.openProductMenu() }
            second.configureIcon(symbol("square.and.pencil", 11), tint: Palette.textSecondary,
                                 help: String(localized: "New chat (⌘N)"))
            second.invoke = { actions.newChat(in: line.id) }
            makeMenu = { [weak self] in
                guard let self else { return NSMenu() }
                return self.menu([
                    self.item(String(localized: "New chat")) { actions.newChat(in: line.id) },
                    self.item(self.pinTitle(line.pinned)) { actions.togglePin(product: line.id) },
                    self.item(String(localized: "Rename…")) { actions.rename(product: line.id) },
                    .separator(),
                    self.item(String(localized: "Remove product…"), destructive: true) {
                        actions.remove(product: line.id)
                    }
                ])
            }

        case .chat(let line), .agentChat(let line):
            label.stringValue = line.title
            label.textColor = NSColor(line.selected ? Palette.text : Palette.textSecondary)
            primary.selected = line.selected
            primary.invoke = { actions.openChat(line.id) }
            primary.toolTip = line.title
            mark = line.mark
            let archive: () -> Void = { [weak self] in self?.askToArchive(line.id, actions: actions) }
            let canPin = kind == .chat
            if canPin {
                pinned = line.pinned
                first.configureIcon(symbol(line.pinned ? "pin.fill" : "pin", 10),
                                    tint: line.pinned ? Palette.accentEmphasis : Palette.textSecondary,
                                    help: pinTitle(line.pinned))
                first.invoke = { actions.togglePin(chat: line.id) }
            } else {
                glyph.image = symbol("sparkles", 10, .medium)
                glyph.contentTintColor = NSColor(line.selected ? Palette.textSecondary : Palette.textFaint)
            }
            second.configureIcon(symbol("archivebox", 10), tint: Palette.textSecondary,
                                 help: String(localized: "Archive"))
            second.invoke = archive
            makeMenu = { [weak self] in
                guard let self else { return NSMenu() }
                var items: [NSMenuItem] = []
                if canPin {
                    items.append(self.item(self.pinTitle(line.pinned)) { actions.togglePin(chat: line.id) })
                }
                items.append(self.item(String(localized: "Rename…")) { actions.rename(chat: line.id) })
                items.append(self.item(String(localized: "Make it an automation…")) { actions.makeAutomation(fromChat: line.id) })
                items.append(.separator())
                items.append(self.item(String(localized: "Archive chat…"), invoke: archive))
                return self.menu(items)
            }

        case .run(let line):
            label.stringValue = line.title
            label.textColor = NSColor(line.selected ? Palette.text : Palette.textSecondary)
            glyph.image = symbol("clock.arrow.2.circlepath", 9, .medium)
            glyph.contentTintColor = NSColor(line.selected ? Palette.textSecondary : Palette.textFaint)
            primary.selected = line.selected
            primary.toolTip = line.help
            mark = line.mark
            let open = { actions.openRun(chatID: line.chatID, runID: line.runID) }
            primary.invoke = open
            makeMenu = { [weak self] in
                guard let self else { return NSMenu() }
                var items = [self.item(String(localized: "Open conversation"), invoke: open)]
                if let id = line.automationID {
                    items.append(self.item(String(localized: "Open the automation")) { actions.openAutomation(id) })
                }
                return self.menu(items)
            }

        case .archived(let line):
            label.stringValue = line.title
            label.textColor = NSColor(line.selected ? Palette.text : Palette.textFaint)
            primary.selected = line.selected
            primary.toolTip = String(format: String(localized: "Read “%@” — it stays in Archives"), line.title)
            let open = { actions.readArchived(line.id) }
            primary.invoke = open
            makeMenu = { [weak self] in
                guard let self else { return NSMenu() }
                return self.menu([
                    self.item(String(localized: "Open"), invoke: open),
                    self.item(String(localized: "Unarchive")) { actions.unarchive(line.id) }
                ])
            }

        case .agentHeader(let id, let total, let waiting, let unfolded, let forced):
            configureFold(String(localized: "Agent's chats"), total: total, unfolded: unfolded)
            mark = waiting && !unfolded ? .waiting : .none
            primary.isEnabled = !forced
            primary.invoke = { actions.fold { SidebarCell.toggle(id, in: &$0.agentOpen) } }

        case .moreAgentChats(let id, let all):
            label.stringValue = all ? String(localized: "Show fewer") : String(localized: "Show all")
            primary.invoke = { actions.fold { SidebarCell.toggle(id, in: &$0.allAgentChats) } }

        case .runsHeader(let id, let total, let waiting, let unfolded):
            configureFold(String(localized: "Automations"), total: total, unfolded: unfolded)
            mark = waiting && !unfolded ? .waiting : .none
            primary.toolTip = unfolded ? String(localized: "Hide this product's automation runs")
                : String(localized: "Show this product's automation runs")
            primary.invoke = { actions.fold { SidebarCell.toggle(id, in: &$0.runsOpen) } }

        case .archivesHeader(let id, let total, let unfolded, let forced):
            configureFold(String(localized: "Archives"), total: total, unfolded: unfolded)
            primary.isEnabled = !forced
            primary.toolTip = unfolded ? String(localized: "Hide this product's archived chats")
                : String(localized: "Show this product's archived chats")
            primary.invoke = { actions.fold { SidebarCell.toggle(id, in: &$0.archivesOpen) } }

        case .more(let id, let expanded, let folded):
            label.stringValue = expanded ? String(localized: "Show less") : String(localized: "Show more")
            primary.toolTip = expanded ? String(localized: "Fold the older threads away")
                : String(format: String(localized: "%lld more in this product"), folded)
            primary.invoke = { actions.fold { SidebarCell.toggle(id, in: &$0.expanded) } }

        case .moreRuns(let id, let all, let total):
            label.stringValue = all ? String(localized: "Show fewer") : Fmt.count("Show all %lld runs", total)
            primary.invoke = { actions.fold { SidebarCell.toggle(id, in: &$0.allRuns) } }
        }

        let hasCount = kind == .agentHeader || kind == .runsHeader || kind == .archivesHeader
        primary.setAccessibilityLabel(hasCount ? "\(label.stringValue) \(count.stringValue)" : label.stringValue)
        primary.setAccessibilityHelp(primary.toolTip)
        if makeMenu != nil {
            for button in buttons {
                button.contextMenu = { [weak self] in self?.currentMenu() }
            }
        }
        if hasStatus { status.show(mark) }
        needsHoverSync = true
        updateTrailing()
        primary.paint()
        observeVisibility()
    }

    private func configureFold(_ title: String, total: Int, unfolded: Bool) {
        label.stringValue = title
        count.stringValue = "\(total)"
        glyph.image = symbol(unfolded ? "chevron.down" : "chevron.right", 9, .semibold)
        glyph.contentTintColor = NSColor(Palette.textFaint)
    }

    private static func toggle(_ id: UUID, in set: inout Set<UUID>) {
        if !set.insert(id).inserted { set.remove(id) }
    }

    private func pinTitle(_ pinned: Bool) -> String {
        pinned ? String(localized: "Unpin") : String(localized: "Pin to top")
    }

    func clearHover() { buttons.forEach { $0.resetHover() } }

    func readHover() {
        needsHoverSync = true
        needsLayout = true
    }

    private func updateTrailing() {
        let showControls = hasHoverControls && primary.hovering
        if hasHoverControls {
            first.isHidden = !showControls || kind == .agentChat
            second.isHidden = !showControls
            if !showControls {
                first.resetHover()
                second.resetHover()
            }
            pin.isHidden = showControls || !(pinned || mark == .pinned)
        }
        if hasStatus {
            status.isHidden = showControls || status.markWidth == 0
            if status.isHidden { status.stopPulse() }
        }
        needsLayout = true
    }

    override func resizeSubviews(withOldSize oldSize: NSSize) {
        super.resizeSubviews(withOldSize: oldSize)
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let height = SidebarMetrics.contentHeight(kind)
        let width = bounds.width
        let right = width - Rail.inset
        var start = Rail.text
        var end = right
        let syncHover = needsHoverSync
        needsHoverSync = false
        var buttonWidth = width
        if kind != .productsHeader {
            primary.frame = NSRect(x: 0, y: 0, width: width, height: height)
            if syncHover { primary.syncHover() }
        }

        switch kind {
        case .productsHeader:
            let chevronWidth = glyph.image?.size.width ?? 0
            let titleWidth = textWidth(of: label) + Self.textFieldPadding
            buttonWidth = min(max(0, width - 24), titleWidth + 14 + chevronWidth)
            start = 6
            end = buttonWidth - 8 - chevronWidth
            positionGlyph(centerX: end + 2 + chevronWidth / 2, height: height)
            layoutIcon(first, x: width - 24, size: 24, height: height)

        case .product, .chat:
            let markStart = layoutTrailingMark(right: right, height: height)
            layoutIcon(first, x: width - 48, size: 22, height: height)
            layoutIcon(second, x: width - 25, size: 22, height: height)
            end = markStart < right ? markStart - 4 : right
            if primary.hovering { end = first.frame.minX - 4 }
            if kind == .product { layoutIcon(leading, x: Rail.inset, size: Rail.glyph, height: height) }

        case .agentChat:
            positionGlyph(centerX: Rail.text + 6, height: height)
            start += 12 + 7
            let markStart = layoutTrailingMark(right: right, height: height)
            layoutIcon(second, x: width - 25, size: 22, height: height)
            end = markStart < right ? markStart - 4 : right
            if primary.hovering { end = second.frame.minX - 4 }

        case .run:
            positionGlyph(centerX: Rail.text + 6, height: height)
            start += 12 + 7
            end = layoutTrailingMark(right: right, height: height) - (status.isHidden ? 15 : 22)

        case .archived:
            start += 12
            end -= 8

        case .moreAgentChats, .moreRuns:
            start += 12

        case .agentHeader, .runsHeader, .archivesHeader:
            let chevronWidth = glyph.image?.size.width ?? 0
            positionGlyph(centerX: right - chevronWidth / 2, height: height)
            let countWidth = textWidth(of: count) + Self.textFieldPadding
            let dotSpace: CGFloat = hasStatus && !status.isHidden ? status.markWidth + 6 : 0
            let countLimit = right - chevronWidth - 6 - dotSpace - countWidth
            let countStart = max(start, min(start + textWidth(of: label) + 6, countLimit))
            layoutLabel(count, x: countStart, width: countWidth, height: height)
            if dotSpace > 0 { layoutStatus(right: countStart + countWidth + dotSpace, height: height) }
            end = countStart - 6 + Self.textFieldPadding

        case .more: break
        }

        if kind == .productsHeader {
            primary.frame = NSRect(x: 0, y: 0, width: buttonWidth, height: height)
            if syncHover { primary.syncHover() }
        }
        if syncHover {
            for button in buttons where button !== primary { button.syncHover() }
        }
        layoutLabel(label, x: start, width: end - start, height: height)
        if mark == .working { status.updatePulse() }
        updateIconPickerAnchor()
    }

    private func textWidth(of field: NSTextField) -> CGFloat {
        guard let font = field.font else { return 0 }
        return ceil((field.stringValue as NSString).size(withAttributes: [.font: font]).width)
    }

    private func positionGlyph(centerX: CGFloat, height: CGFloat) {
        let size = glyph.image?.size ?? .zero
        glyph.frame = NSRect(x: centerX - size.width / 2, y: (height - size.height) / 2,
                             width: size.width, height: size.height)
    }

    private func layoutLabel(_ field: NSTextField, x: CGFloat, width: CGFloat, height: CGFloat) {
        let textHeight = field.intrinsicContentSize.height
        field.frame = NSRect(x: x, y: ((height - textHeight) / 2).rounded(.down),
                             width: max(0, width), height: textHeight)
    }

    private func layoutIcon(_ button: SidebarButton, x: CGFloat, size: CGFloat, height: CGFloat) {
        button.frame = NSRect(x: x, y: (height - size) / 2, width: size, height: size)
        button.art.frame = button.bounds
    }

    private func layoutTrailingMark(right: CGFloat, height: CGFloat) -> CGFloat {
        layoutStatus(right: right, height: height)
        let start = right - (status.isHidden ? 0 : status.markWidth)
        guard hasHoverControls, !pin.isHidden, let size = pin.image?.size else { return start }
        let x = start - size.width - (status.isHidden ? 0 : 1)
        pin.frame = NSRect(x: x, y: (height - size.height) / 2, width: size.width, height: size.height)
        return x
    }

    private func layoutStatus(right: CGFloat, height: CGFloat) {
        guard !status.isHidden else { return }
        status.frame = NSRect(x: right - (status.markWidth + 12) / 2, y: (height - 12) / 2,
                              width: 12, height: 12)
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow !== window {
            closeTransientUI()
            if mark == .working { status.stopPulse() }
        }
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            needsHoverSync = true
            needsLayout = true
        }
        observeVisibility()
    }

    override func viewDidHide() {
        super.viewDidHide()
        closeTransientUI()
        primary.resetHover()
        if mark == .working { status.stopPulse() }
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        if mark == .working { status.updatePulse() }
    }

    private func observeVisibility() {
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.removeObserver(self)
        NotificationCenter.default.removeObserver(self)
        guard window != nil else { return }
        if mark == .working {
            workspace.addObserver(self, selector: #selector(pulseVisibilityChanged(_:)),
                                  name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
            status.updatePulse()
        }
        if mark == .working || popover?.isShown == true, let clip = enclosingScrollView?.contentView {
            clip.postsBoundsChangedNotifications = true
            NotificationCenter.default.addObserver(self, selector: #selector(clipBoundsChanged(_:)),
                                                   name: NSView.boundsDidChangeNotification, object: clip)
        }
    }

    @objc private func pulseVisibilityChanged(_ notification: Notification) { status.updatePulse() }

    @objc private func clipBoundsChanged(_ notification: Notification) {
        if mark == .working { status.updatePulse() }
        updateIconPickerAnchor(clipMoved: true)
    }

    private func closeTransientUI() {
        closeIconPicker()
        activeMenu?.cancelTracking()
        activeMenu = nil
    }

    private var iconPickerAnchor: NSRect {
        leading.bounds.intersection(leading.visibleRect)
    }

    private var iconPickerEdge: NSRectEdge {
        leading.userInterfaceLayoutDirection == .rightToLeft ? .minX : .maxX
    }

    private func showIconPicker(for id: UUID, actions: SidebarActions) {
        window?.contentView?.layoutSubtreeIfNeeded()
        let anchor = iconPickerAnchor
        guard leading.window != nil, !anchor.isEmpty,
              let controller = actions.iconPicker(for: id) else { return }
        closeIconPicker()
        let picker = NSPopover()
        picker.behavior = .transient
        picker.delegate = self
        picker.contentViewController = controller
        // Give AppKit the hosted picker's size before it places the popover.
        controller.view.layoutSubtreeIfNeeded()
        let size = controller.view.fittingSize
        if size.width > 0, size.height > 0 { picker.contentSize = size }

        picker.show(relativeTo: anchor, of: leading, preferredEdge: iconPickerEdge)
        guard picker.isShown else { return }
        popover = picker
        observeVisibility()
    }

    private func updateIconPickerAnchor(clipMoved: Bool = false) {
        guard let picker = popover, picker.isShown else { return }
        let anchor = iconPickerAnchor
        if anchor.isEmpty {
            closeIconPicker()
        } else if clipMoved {
            // Scrolling moves the tile in the window without changing its local bounds.
            picker.show(relativeTo: anchor, of: leading, preferredEdge: iconPickerEdge)
        } else if picker.positioningRect != anchor {
            picker.positioningRect = anchor
        }
    }

    private func closeIconPicker() {
        guard let picker = popover else { return }
        popover = nil
        picker.close()
        observeVisibility()
    }

    func popoverDidClose(_ notification: Notification) {
        guard let picker = notification.object as? NSPopover, picker === popover else { return }
        popover = nil
        observeVisibility()
    }

    private func askToArchive(_ id: UUID, actions: SidebarActions) {
        guard let window, let chat = actions.archivable(chat: id) else { return }
        let alert = NSAlert()
        alert.messageText = String(format: String(localized: "Archive “%@”?"), chat.title)
        alert.informativeText = actions.archiveMessage(chat: id)
        alert.addButton(withTitle: String(localized: "Archive")).hasDestructiveAction = true
        alert.addButton(withTitle: String(localized: "Cancel")).keyEquivalent = "\u{1b}"
        alert.beginSheetModal(for: window) { response in
            if response == .alertFirstButtonReturn { actions.archive(chat: id) }
        }
    }

    // MARK: TestDrive — the sidebar probe reaches a row by its title.

    var driveTitle: String { label.stringValue }
    func driveHover(_ on: Bool) { primary.driveHover(on) }
    var driveHovering: Bool { buttons.contains(where: \.hovering) }
    /// The row's context menu, as a right-click would show it.
    func driveMenu() -> NSMenu? { makeMenu?() }
    /// A click on the row, the icon tile, or one of its hover buttons (0 = first, 1 = second).
    func driveClick(_ part: String) {
        switch part {
        case "icon": leading.performClick(nil)
        case "first": first.performClick(nil)
        case "second": second.performClick(nil)
        default: primary.performClick(nil)
        }
    }

    private func openProductMenu() {
        guard let menu = currentMenu() else { return }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: first.bounds.maxY), in: first)
    }

    private func currentMenu() -> NSMenu? {
        let menu = makeMenu?()
        activeMenu = menu
        return menu
    }

    private func menu(_ items: [NSMenuItem]) -> NSMenu {
        let menu = NSMenu()
        for item in items { menu.addItem(item) }
        return menu
    }

    private func item(_ title: String, destructive: Bool = false,
                      invoke: @escaping () -> Void) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: #selector(chooseMenuItem(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = SidebarMenuAction(invoke)
        if destructive {
            item.attributedTitle = NSAttributedString(string: title, attributes: [.foregroundColor: NSColor(Palette.red)])
        }
        return item
    }

    @objc private func chooseMenuItem(_ sender: NSMenuItem) { (sender.representedObject as? SidebarMenuAction)?.invoke() }
}
