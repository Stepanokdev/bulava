import XCTest
import AppKit
@testable import Bulava

/// 23 Dec, his tenders chat: ⌘F on a chat just opened found «відправляє» in a three-page answer,
/// and the thread stood on that answer's first line with the word a screen below, under the
/// composer. The anchor the text lays at the phrase's height was not found by the stack. Now the
/// text holding the result puts the phrase in view itself once the jump has settled.
nonisolated final class FindAimsAtThePhraseTests: XCTestCase {

    @MainActor private func thread(with text: String) -> (NSScrollView, ProseNSTextView, NSView) {
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 700, height: 600))
        let document = FlippedView(frame: NSRect(x: 0, y: 0, width: 700, height: 6000))
        scroll.documentView = document
        let segment = ProseDocument.make(text).parts.compactMap { part -> ProseTextSegment? in
            if case .text(let segment) = part.segment { return segment }
            return nil
        }.first!
        let view = ProseNSTextView.make()
        view.load(segment)
        view.frame = NSRect(x: 0, y: 1200, width: 680, height: segment.height(forWidth: 680))
        document.addSubview(view)
        let window = NSWindow(contentRect: scroll.frame, styleMask: [.borderless], backing: .buffered, defer: true)
        window.contentView = scroll
        return (scroll, view, document)
    }

    private static let longAnswer: String = {
        let filler = (1...40).map { "Рядок \($0): що зроблено, що перевірено і що лишилось на завтра." }
        return (filler + ["Резюме обробляються як персональні дані. Відправляєш ти."]).joined(separator: "\n\n")
    }()

    @MainActor private func phraseTop(_ view: ProseNSTextView, _ scroll: NSScrollView, _ phrase: String) -> CGFloat {
        let range = (view.string as NSString).range(of: phrase, options: .caseInsensitive)
        let layout = view.layoutManager!, container = view.textContainer!
        layout.ensureLayout(for: container)
        var rect = layout.boundingRect(forGlyphRange: layout.glyphRange(forCharacterRange: range, actualCharacterRange: nil),
                                       in: container)
        rect.origin.y += view.textContainerOrigin.y
        let inClip = view.convert(rect, to: scroll.contentView)
        return inClip.minY - scroll.contentView.bounds.minY
    }

    @MainActor func testASettledJumpPutsThePhraseUnderTheFindBar() {
        let (scroll, view, _) = thread(with: Self.longAnswer)
        let range = (view.string as NSString).range(of: "відправляєш", options: .caseInsensitive)
        XCTAssertNotEqual(range.location, NSNotFound)
        view.mark([ProseMatch(range: range, occurrence: 0, isActive: true)])
        XCTAssertGreaterThan(phraseTop(view, scroll, "відправляєш"), 600, "the phrase starts off screen")

        view.aim(1)
        let top = phraseTop(view, scroll, "відправляєш")
        XCTAssertEqual(top, 72, accuracy: 1, "the phrase stands just under the find bar")
    }

    @MainActor func testTheSameJumpAimsOnceAndAnInactiveTextNever() {
        let (scroll, view, _) = thread(with: Self.longAnswer)
        let range = (view.string as NSString).range(of: "відправляєш", options: .caseInsensitive)
        view.mark([ProseMatch(range: range, occurrence: 0, isActive: true)])
        view.aim(1)
        // He scrolls on; the same settled jump redrawn must not pull him back.
        scroll.contentView.scroll(to: .zero)
        view.aim(1)
        XCTAssertEqual(scroll.contentView.bounds.minY, 0)

        // A text whose occurrence is not the one he is on never moves the thread.
        view.mark([ProseMatch(range: range, occurrence: 0, isActive: false)])
        view.aim(2)
        XCTAssertEqual(scroll.contentView.bounds.minY, 0)
    }
}

private final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}
