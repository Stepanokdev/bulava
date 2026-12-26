import AppKit
import SwiftUI

/// Where a drag over a chat is, told by the two views that can receive it: the chat, and the
/// field, which takes over from it while the pointer is on the field.
@MainActor @Observable final class ChatFileDropState {
    var overChat = false
    var overField = false
    var targeted: Bool { overChat || overField }
}

extension View {
    /// Files and pictures dropped anywhere on this chat become attachments of its draft. Both faces
    /// of a chat — the full one and Busy Chat — take them the same way.
    func chatFileDrop(productID: UUID) -> some View { modifier(ChatFileDrop(productID: productID)) }
}

private struct ChatFileDrop: ViewModifier {
    @Environment(AppModel.self) private var model
    @Environment(\.surfaceShown) private var surfaceShown
    let productID: UUID

    @State private var drop = ChatFileDropState()

    /// A chat kept under a section is not on screen, whatever the pointer is over.
    private var accepts: Bool { surfaceShown && model.takesAttachments(for: productID) }

    func body(content: Content) -> some View {
        ZStack {
            content
            if drop.targeted, accepts { overlay }
        }
        .background(AttachmentDropArea(
            accepts: accepts,
            onOver: { drop.overChat = $0 },
            onDrop: { model.importDrop(from: $0, slot: model.draftSlot(for: productID), overText: true) }))
        .animation(Motion.hover, value: drop.targeted)
        .environment(drop)
    }

    private var overlay: some View {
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
}

/// The chat's drop area, an AppKit one and not `.onDrop`. SwiftUI collects a file the drag only
/// promises (a picture from Photos, an attachment from Mail) before the drop is handed over; with
/// a ready file beside it, one of the two was lost. AppKit
/// gives the whole pasteboard and lets each promise be asked for.
///
/// It lies behind the chat; the field, a drop destination of its own, comes first where it is.
private struct AttachmentDropArea: NSViewRepresentable {
    let accepts: Bool
    let onOver: @MainActor (Bool) -> Void
    let onDrop: @MainActor (NSPasteboard) -> Bool

    func makeNSView(context: Context) -> AttachmentDropView { AttachmentDropView() }

    func updateNSView(_ view: AttachmentDropView, context: Context) {
        view.onOver = onOver
        view.onDrop = onDrop
        view.accepts = accepts
    }
}

final class AttachmentDropView: NSView {
    var onOver: @MainActor (Bool) -> Void = { _ in }
    var onDrop: @MainActor (NSPasteboard) -> Bool = { _ in false }
    /// Registered only while it takes something: a chat kept hidden must not stand in the way of
    /// the one on screen.
    var accepts = false {
        didSet {
            guard accepts != oldValue else { return }
            if accepts { registerForDraggedTypes(AttachmentPasteboard.draggedTypes) } else { unregisterDraggedTypes() }
        }
    }
    private var taking = false {
        didSet { if taking != oldValue { onOver(taking) } }
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        taking = accepts && AttachmentPasteboard.dragHasAttachments(sender.draggingPasteboard, overText: true)
        return taking ? .copy : []
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation { taking ? .copy : [] }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) { taking = false }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        defer { taking = false }
        return accepts && onDrop(sender.draggingPasteboard)
    }
}
