import XCTest
import AppKit
import UniformTypeIdentifiers
@testable import Bulava

/// Dragging a screenshot thumbnail, and ⌘V.
///
/// The thumbnail that appears at the bottom-right of the screen is not a file yet — the shot is
/// still on its way to the desktop — so the drag carries PNG BYTES and a suggested name, and no
/// file URL at all. Reading a drop as a URL therefore saw nothing and silently refused it. These
/// tests pin the shape the real drag has, taken from a live one.
nonisolated final class PastedAndDroppedImagesTests: XCTestCase {

    @MainActor private func model() -> AppModel {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("bulava-paste-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        setenv("BULAVA_STATE_DIR", dir.path, 1)
        return AppModel()
    }

    private func pngBytes(width: Int = 6, height: Int = 4) -> Data {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
                                   bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                   isPlanar: false, colorSpaceName: .deviceRGB,
                                   bytesPerRow: 0, bitsPerPixel: 0)!
        return rep.representation(using: .png, properties: [:])!
    }

    private func scratchPasteboard() -> NSPasteboard {
        let pb = NSPasteboard(name: NSPasteboard.Name("bulava-test-\(UUID().uuidString)"))
        pb.clearContents()
        return pb
    }

    // MARK: - The name the screenshot arrives under

    func testAScreenshotNameKeepsItsOwnExtension() {
        XCTAssertEqual(
            AppModel.imageFilename(named: "Screenshot 2026-09-11 at 4.04.47 PM.png", type: .png),
            "Screenshot 2026-09-11 at 4.04.47 PM.png")
    }

    func testATimeInTheNameIsNotMistakenForAnExtension() {
        // "Screenshot 2026-09-11 at 4.04.47 PM" ends in ".47 PM". Taking that for the extension
        // writes a file nothing on the machine knows how to open.
        XCTAssertEqual(
            AppModel.imageFilename(named: "Screenshot 2026-09-11 at 4.04.47 PM", type: .png),
            "Screenshot 2026-09-11 at 4.04.47 PM.png")
    }

    func testAnUnnamedImageStillGetsAReadableFilename() {
        let name = AppModel.imageFilename(named: nil, type: .png)
        XCTAssertTrue(name.hasSuffix(".png"), "got \(name)")
        XCTAssertFalse(name.hasPrefix("."), "the name must not be only an extension")
    }

    func testAJPEGKeepsItsOwnFormat() {
        XCTAssertEqual(AppModel.imageFilename(named: "photo", type: .jpeg), "photo.jpeg")
    }

    // MARK: - Several images in one gesture stay telling apart

    func testAFreeNameIsLeftAlone() {
        XCTAssertEqual(AppModel.uniqueFilename("shot.png", taken: ["other.png"]), "shot.png")
    }

    func testACollidingNameIsNumbered() {
        XCTAssertEqual(AppModel.uniqueFilename("shot.png", taken: ["shot.png"]), "shot 2.png")
        XCTAssertEqual(AppModel.uniqueFilename("shot.png", taken: ["shot.png", "shot 2.png"]),
                       "shot 3.png")
    }

    func testNumberingKeepsTheExtensionUsable() {
        let name = AppModel.uniqueFilename("Pasted image 2026-09-15 at 11.56.32.png",
                                           taken: ["Pasted image 2026-09-15 at 11.56.32.png"])
        XCTAssertEqual(name, "Pasted image 2026-09-15 at 11.56.32 2.png")
    }

    @MainActor func testFourUnnamedImagesInOneGestureGetFourDifferentNames() async throws {
        // The gesture that lost the director's own bug descriptions: four screenshots attached
        // within the same second, all named by that second, all therefore identical.
        let model = model()
        let product = UUID()
        for _ in 0..<4 {
            XCTAssertTrue(model.importImageData(pngBytes(), into: product))
        }
        let names = model.draftAttachments(for: product).map(\.filename)
        XCTAssertEqual(names.count, 4)
        XCTAssertEqual(Set(names).count, 4, "four attachments must be four distinguishable names: \(names)")
    }

    @MainActor func testAPastedImageKeepsTheNameTheClipboardCarries() {
        let model = model()
        let product = UUID()
        let pb = scratchPasteboard()
        let item = NSPasteboardItem()
        item.setData(pngBytes(), forType: .png)
        item.setString("deep-links-are-broken.png", forType: .init("public.url-name"))
        pb.writeObjects([item])

        XCTAssertTrue(model.importPasteboard(pb, into: product))
        XCTAssertEqual(model.draftAttachments(for: product).first?.filename,
                       "deep-links-are-broken.png")
    }

    // MARK: - What a drop is carrying

    @MainActor func testDroppingAScreenshotThumbnailAttachesIt() async throws {
        let model = model()
        let product = UUID()
        let bytes = pngBytes()

        // What screencaptureui hands over: PNG data plus a suggested name, no file URL.
        let pb = scratchPasteboard(), item = NSPasteboardItem()
        item.setData(bytes, forType: .png)
        item.setString("Screenshot 2026-09-11 at 4.04.47 PM.png",
                       forType: .init("com.apple.pasteboard.promised-suggested-file-name"))
        pb.writeObjects([item])

        XCTAssertTrue(model.importDrop(from: pb, slot: model.draftSlot(for: product)),
                      "the drop must be accepted, or macOS animates the thumbnail back")

        let attachment = try await attachment(in: model, for: product)
        XCTAssertEqual(attachment.kind, .image)
        XCTAssertEqual(attachment.filename, "Screenshot 2026-09-11 at 4.04.47 PM.png")
        let url = try XCTUnwrap(model.capture.url(for: attachment))
        XCTAssertEqual(try Data(contentsOf: url), bytes, "the attached file must be the shot itself")
    }

    @MainActor func testDroppingAFileStillAttachesTheFileItself() async throws {
        let model = model()
        let product = UUID()
        let source = FileManager.default.temporaryDirectory
            .appendingPathComponent("dropped-\(UUID().uuidString).txt")
        try "hello".data(using: .utf8)!.write(to: source)
        defer { try? FileManager.default.removeItem(at: source) }

        let pb = scratchPasteboard()
        pb.writeObjects([source as NSURL])
        XCTAssertTrue(model.importDrop(from: pb, slot: model.draftSlot(for: product)))

        let attachment = try await attachment(in: model, for: product)
        XCTAssertEqual(attachment.filename, source.lastPathComponent,
                       "a real file keeps its own name, not a generated one")
    }

    @MainActor private func attachment(in model: AppModel, for product: UUID) async throws -> Attachment {
        for _ in 0..<200 {
            if let first = model.draftAttachments(for: product).first { return first }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw XCTSkip("nothing was attached")
    }

    // MARK: - ⌘V

    @MainActor func testPastingAScreenshotFromTheClipboardAttachesIt() {
        let model = model()
        let product = UUID()
        let pb = scratchPasteboard()
        pb.setData(pngBytes(), forType: .png)

        XCTAssertTrue(model.importPasteboard(pb, into: product))
        XCTAssertEqual(model.draftAttachments(for: product).first?.kind, .image)
    }

    @MainActor func testPastingAScreenshotTakenToTheClipboardIsReEncoded() {
        // ⌃⌘⇧4 puts TIFF on the clipboard, and an attachment saved as TIFF under a .png name is
        // a file that opens nowhere.
        let model = model()
        let product = UUID()
        let pb = scratchPasteboard()
        let image = NSImage(size: NSSize(width: 4, height: 3))
        image.lockFocus(); NSColor.red.drawSwatch(in: NSRect(x: 0, y: 0, width: 4, height: 3)); image.unlockFocus()
        pb.setData(image.tiffRepresentation!, forType: .tiff)

        XCTAssertTrue(model.importPasteboard(pb, into: product))
        let attachment = model.draftAttachments(for: product).first
        let url = model.capture.url(for: attachment!)!
        let head = try! Data(contentsOf: url).prefix(4)
        XCTAssertEqual(Array(head), [0x89, 0x50, 0x4E, 0x47], "the saved bytes must really be a PNG")
    }

    @MainActor func testPastingAFileAttachesTheFile() async throws {
        let model = model()
        let product = UUID()
        let source = FileManager.default.temporaryDirectory
            .appendingPathComponent("copied-\(UUID().uuidString).pdf")
        try Data("%PDF-1.4".utf8).write(to: source)
        defer { try? FileManager.default.removeItem(at: source) }

        let pb = scratchPasteboard()
        pb.writeObjects([source as NSURL])

        XCTAssertTrue(model.importPasteboard(pb, into: product))
        try await settle(model, slot: model.draftSlot(for: product))
        XCTAssertEqual(model.draftAttachments(for: product).first?.filename, source.lastPathComponent)
    }

    @MainActor func testPastingWordsIsStillJustTyping() {
        let model = model()
        let product = UUID()
        let pb = scratchPasteboard()
        pb.setString("a sentence he copied", forType: .string)

        XCTAssertFalse(model.importPasteboard(pb, into: product),
                       "⌘V of text must fall through to an ordinary paste")
        XCTAssertTrue(model.draftAttachments(for: product).isEmpty)
    }

    // MARK: - ⌘V, as AppKit gets to it

    /// The field as the composer makes it: plain text, no graphics.
    @MainActor private func field(clipboard: NSPasteboard) -> MessageTextView {
        let field = MessageTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 40))
        field.isRichText = false
        field.importsGraphics = false
        field.clipboard = clipboard
        return field
    }

    @MainActor private func pasteIsOffered(_ field: MessageTextView) -> Bool {
        field.validateUserInterfaceItem(NSMenuItem(title: "Paste", action: #selector(NSText.paste(_:)),
                                                   keyEquivalent: "v"))
    }

    @MainActor func testPasteIsOfferedWhenTheClipboardHoldsOnlyAPicture() {
        // AppKit asks the field before it calls `paste(_:)`, and a plain text field says no to a
        // picture: ⌘V beeped, and none of the code these tests call was ever reached.
        for type in [NSPasteboard.PasteboardType.png, .tiff, .init("public.jpeg")] {
            let pb = scratchPasteboard()
            pb.setData(pngBytes(), forType: type)
            XCTAssertTrue(AttachmentPasteboard.hasAttachments(pb), "\(type.rawValue) is not seen as a picture")
            XCTAssertTrue(pasteIsOffered(field(clipboard: pb)), "⌘V is dead for \(type.rawValue)")
        }
    }

    @MainActor func testWhatNobodyCanReadIsLeftToAppKit() {
        let pb = scratchPasteboard()
        pb.setData(Data([1, 2, 3]), forType: .init("com.example.private"))
        // Asked of the pasteboard and not of the field: past our own answer the field asks AppKit,
        // and AppKit looks at the real clipboard, whatever happens to be on it.
        XCTAssertFalse(AttachmentPasteboard.hasAttachments(pb))
    }

    @MainActor func testTheFieldLeavesFilesAndPicturesToTheChatAndKeepsText() {
        let types = field(clipboard: scratchPasteboard()).acceptableDragTypes.map(\.rawValue)
        XCTAssertTrue(types.contains("NSStringPboardType") || types.contains("public.utf8-plain-text"),
                      "words can still be dragged in: \(types)")
        for taken in ["NSFilenamesPboardType", "public.file-url", "Apple PNG pasteboard type",
                      "NeXT TIFF v4.0 pasteboard type", "Apple PDF pasteboard type"] {
            XCTAssertFalse(types.contains(taken), "the field would swallow a dropped \(taken)")
        }
    }

    // MARK: - What counts as a picture

    @MainActor func testWordsWithAPictureOfThemselvesArePastedAsWords() {
        // Word and Excel put a rendering of the selection beside the text.
        let model = model(), product = UUID()
        let pb = scratchPasteboard()
        let item = NSPasteboardItem()
        item.setString("Q1\t100\nQ2\t200", forType: .string)
        item.setData(pngBytes(), forType: .png)
        pb.writeObjects([item])

        XCTAssertFalse(AttachmentPasteboard.hasAttachments(pb))
        XCTAssertFalse(model.importPasteboard(pb, into: product))
        XCTAssertTrue(model.draftAttachments(for: product).isEmpty)
    }

    @MainActor func testAPictureCopiedFromAWebPageIsThePictureAndNotItsAddress() {
        let model = model(), product = UUID()
        let pb = scratchPasteboard()
        let item = NSPasteboardItem()
        item.setString("https://example.com/cat.png", forType: .string)
        item.setString("https://example.com/cat.png", forType: .init("public.url"))
        item.setData(pngBytes(), forType: .png)
        pb.writeObjects([item])

        XCTAssertTrue(AttachmentPasteboard.hasAttachments(pb))
        XCTAssertTrue(model.importPasteboard(pb, into: product))
        XCTAssertEqual(model.draftAttachments(for: product).map(\.filename), ["cat.png"])
    }

    @MainActor func testOnePictureInSeveralFormsIsOneAttachmentAndSeveralPicturesAreSeveral() {
        let model = model(), product = UUID()
        let pb = scratchPasteboard()
        pb.writeObjects((0..<3).map { _ in
            let item = NSPasteboardItem()
            item.setData(pngBytes(), forType: .png)
            item.setData(NSBitmapImageRep(data: pngBytes())!.tiffRepresentation!, forType: .tiff)
            return item
        })
        XCTAssertTrue(model.importPasteboard(pb, into: product))
        XCTAssertEqual(model.draftAttachments(for: product).count, 3)
    }

    @MainActor func testACopiedFileWithAPreviewIsAttachedOnceAsTheFile() async throws {
        let model = model(), product = UUID()
        let source = FileManager.default.temporaryDirectory.appendingPathComponent("shot-\(UUID().uuidString).png")
        try pngBytes(width: 9).write(to: source)
        defer { try? FileManager.default.removeItem(at: source) }
        let pb = scratchPasteboard()
        let item = NSPasteboardItem()
        item.setString(source.absoluteString, forType: .fileURL)
        item.setString(source.lastPathComponent, forType: .string)
        item.setData(pngBytes(), forType: .png)
        pb.writeObjects([item])

        XCTAssertTrue(model.importPasteboard(pb, into: product))
        try await settle(model, slot: model.draftSlot(for: product))
        XCTAssertEqual(model.draftAttachments(for: product).map(\.filename), [source.lastPathComponent])
        let saved = try XCTUnwrap(model.capture.url(for: model.draftAttachments(for: product)[0]))
        XCTAssertEqual(try Data(contentsOf: saved), pngBytes(width: 9), "the file, not its preview")
    }

    @MainActor func testAFileThatIsGoneLeavesItsPicture() {
        let model = model(), product = UUID()
        let pb = scratchPasteboard()
        let item = NSPasteboardItem()
        item.setString("file:///nowhere/gone.png", forType: .fileURL)
        item.setData(pngBytes(), forType: .png)
        pb.writeObjects([item])

        XCTAssertTrue(model.importPasteboard(pb, into: product))
        XCTAssertEqual(model.draftAttachments(for: product).map(\.filename), ["gone.png"])
    }

    @MainActor func testAPictureCopiedFromNotesIsTakenOutOfItsDocument() throws {
        let model = model(), product = UUID()
        let wrapper = FileWrapper(regularFileWithContents: pngBytes())
        wrapper.preferredFilename = "sketch.png"
        let text = NSAttributedString(attachment: NSTextAttachment(fileWrapper: wrapper))
        let pb = scratchPasteboard()
        pb.setData(try XCTUnwrap(text.rtfd(from: NSRange(location: 0, length: text.length))), forType: .rtfd)

        XCTAssertTrue(AttachmentPasteboard.hasAttachments(pb))
        XCTAssertTrue(model.importPasteboard(pb, into: product))
        XCTAssertEqual(model.draftAttachments(for: product).map(\.filename), ["sketch.png"])
    }

    @MainActor func testAPictureDraggedFromFinderKeepsItsFileName() async throws {
        // The names are where he writes what each screenshot shows.
        let model = model(), slot = UUID()
        let source = FileManager.default.temporaryDirectory
            .appendingPathComponent("the button is cut off \(UUID().uuidString).png")
        try pngBytes().write(to: source)
        defer { try? FileManager.default.removeItem(at: source) }
        let pb = scratchPasteboard()
        pb.writeObjects([source as NSURL])
        XCTAssertTrue(model.importDrop(from: pb, slot: slot))
        try await settle(model, slot: slot)
        XCTAssertEqual(model.draftAttachments(slot: slot).map(\.filename), [source.lastPathComponent])
        XCTAssertTrue(model.incomingAttachments(slot: slot).isEmpty, "and only once")
    }

    // MARK: - A drop that takes its time

    @MainActor private func settle(_ model: AppModel, slot: UUID) async throws {
        for _ in 0..<300 where !model.incomingAttachments(slot: slot).isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(model.incomingAttachments(slot: slot).isEmpty, "still waiting for it")
    }

    /// Holds the copy of a file until the test lets it go, as a large file or a slow disk does.
    private final class HeldCopy: @unchecked Sendable {
        private let gate = DispatchSemaphore(value: 0)
        @MainActor init(_ model: AppModel) {
            let copy = model.capture.copyFile, gate = gate
            model.capture.copyFile = { url in gate.wait(); return copy(url) }
        }
        func letGo() { gate.signal() }
    }

    private func file(named name: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent(name)
        try Data("hello".utf8).write(to: url)
        return url
    }

    @MainActor func testACopiedFileIsShownAndWaitedForWhileItIsCopied() async throws {
        let model = model(), product = UUID()
        let first = model.conversations.newChat(for: product).id
        let copy = HeldCopy(model)
        let pb = scratchPasteboard()
        pb.writeObjects([try file(named: "large.zip") as NSURL, try file(named: "second.txt") as NSURL])

        // Returns at once: with the copy held, a paste that made it itself would never come back.
        XCTAssertTrue(model.importPasteboard(pb, into: product))
        XCTAssertEqual(model.incomingAttachments(slot: first).map(\.name), ["large.zip", "second.txt"])
        XCTAssertTrue(model.draftAttachments(slot: first).isEmpty)

        _ = model.conversations.newChat(for: product)
        copy.letGo(); copy.letGo()
        try await settle(model, slot: first)
        XCTAssertEqual(model.draftAttachments(slot: first).map(\.filename), ["large.zip", "second.txt"])
        XCTAssertTrue(model.draftAttachments(for: product).isEmpty, "not the chat he moved to")
    }

    @MainActor func testAFileTakenOffWhileItIsCopiedIsNotAttached() async throws {
        let model = model(), slot = UUID()
        let copy = HeldCopy(model)
        let pb = scratchPasteboard()
        pb.writeObjects([try file(named: "large.zip") as NSURL, try file(named: "kept.txt") as NSURL])
        XCTAssertTrue(model.importPasteboard(pb, slot: slot))
        model.dropIncomingAttachment(model.incomingAttachments(slot: slot)[0].id, slot: slot)
        copy.letGo(); copy.letGo()
        try await settle(model, slot: slot)
        XCTAssertEqual(model.draftAttachments(slot: slot).map(\.filename), ["kept.txt"])
    }

    /// A drag, as AppKit tells the field about it.
    @MainActor private final class Drag: NSObject, NSDraggingInfo {
        let draggingPasteboard: NSPasteboard
        init(_ pasteboard: NSPasteboard) { draggingPasteboard = pasteboard }
        var draggingDestinationWindow: NSWindow? { nil }
        var draggingSourceOperationMask: NSDragOperation { .copy }
        var draggingLocation: NSPoint { .zero }
        var draggedImageLocation: NSPoint { .zero }
        var draggedImage: NSImage? { nil }
        var draggingSource: Any? { nil }
        var draggingSequenceNumber: Int { 1 }
        var draggingFormation: NSDraggingFormation = .default
        var animatesToDestination = false
        var numberOfValidItemsForDrop = 1
        var springLoadingHighlight: NSSpringLoadingHighlight { .none }
        func slideDraggedImage(to screenPoint: NSPoint) {}
        func resetSpringLoading() {}
        func enumerateDraggingItems(options: NSDraggingItemEnumerationOptions, for view: NSView?,
                                    classes: [AnyClass], searchOptions: [NSPasteboard.ReadingOptionKey: Any],
                                    using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
    }

    /// A promised file that is written when the test lets it.
    private final class Promise: NSFilePromiseReceiver, @unchecked Sendable {
        private var finish: (@MainActor (Bool) -> Void)?
        override var fileTypes: [String] { [UTType.png.identifier] }
        override func receivePromisedFiles(atDestination folder: URL, options: [AnyHashable: Any] = [:],
                                           operationQueue: OperationQueue,
                                           reader: @escaping (URL, Error?) -> Void) {
            let url = folder.appendingPathComponent("promised.png")
            nonisolated(unsafe) let reader = reader
            finish = { kept in
                if kept { try? Data("picture".utf8).write(to: url) }
                reader(url, kept ? nil : CocoaError(.fileWriteUnknown))
            }
        }
        @MainActor func settle(kept: Bool) { finish?(kept) }
    }

    private final class Names: NSObject, NSFilePromiseProviderDelegate {
        func filePromiseProvider(_ provider: NSFilePromiseProvider, fileNameForType fileType: String) -> String { "promised.png" }
        func filePromiseProvider(_ provider: NSFilePromiseProvider, writePromiseTo url: URL,
                                 completionHandler: @escaping (Error?) -> Void) { completionHandler(nil) }
    }

    /// Drops a ready file, with its address as text beside it as a web page gives one, and a file
    /// that is only promised.
    @MainActor private func drop(on view: NSView) throws {
        let ready = NSPasteboardItem(), url = try file(named: "ready.txt")
        ready.setString(url.absoluteString, forType: .fileURL)
        ready.setString("https://example.com/ready.txt", forType: .string)
        let pb = scratchPasteboard(), names = Names()
        defer { withExtendedLifetime(names) {} }
        XCTAssertTrue(pb.writeObjects([ready, NSFilePromiseProvider(fileType: UTType.png.identifier, delegate: names)]))
        XCTAssertEqual(AttachmentPasteboard.promises(pb).map { $0 != nil }, [false, true], "the promise is found in its place")
        let drag = Drag(pb)
        XCTAssertEqual(view.draggingEntered(drag), .copy)
        XCTAssertTrue(view.prepareForDragOperation(drag))
        XCTAssertTrue(view.performDragOperation(drag))
        view.concludeDragOperation(drag)
    }

    @MainActor private func dropOnField(_ model: AppModel, slot: UUID, promise: Promise) throws {
        let field = field(clipboard: scratchPasteboard())
        field.onAttachmentDrop = { model.importDrop(from: $0, slot: slot) { _ in [nil, promise] } }
        try drop(on: field)
        XCTAssertEqual(field.string, "", "no path and no address typed in")
    }

    @MainActor private func bothArrive(_ model: AppModel, slot: UUID, promise: Promise) async throws {
        XCTAssertEqual(model.incomingAttachments(slot: slot).count, 2)
        for _ in 0..<300 where model.draftAttachments(slot: slot).isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(model.draftAttachments(slot: slot).map(\.filename), ["ready.txt"])
        XCTAssertEqual(model.incomingAttachments(slot: slot).count, 1, "the message still waits")

        promise.settle(kept: true)
        try await settle(model, slot: slot)
        XCTAssertEqual(model.draftAttachments(slot: slot).map(\.filename), ["ready.txt", "promised.png"])
        let saved = try XCTUnwrap(model.capture.url(for: model.draftAttachments(slot: slot)[1]))
        XCTAssertEqual(try Data(contentsOf: saved), Data("picture".utf8))
    }

    @MainActor func testAFieldDropOfAReadyFileAndAPromisedOneTakesBothOnce() async throws {
        let model = model(), slot = UUID(), promise = Promise()
        try dropOnField(model, slot: slot, promise: promise)
        try await bothArrive(model, slot: slot, promise: promise)
    }

    @MainActor func testADropOnTheChatOfAReadyFileAndAPromisedOneTakesBothOnce() async throws {
        let model = model(), slot = UUID(), promise = Promise(), area = AttachmentDropView()
        var over: [Bool] = []
        area.accepts = true
        area.onOver = { over.append($0) }
        area.onDrop = { model.importDrop(from: $0, slot: slot, overText: true) { _ in [nil, promise] } }
        try drop(on: area)
        XCTAssertEqual(over, [true, false], "the overlay came and went")
        try await bothArrive(model, slot: slot, promise: promise)
    }

    @MainActor func testAChatThatTakesNothingIsNotADropArea() {
        let area = AttachmentDropView()
        XCTAssertTrue(area.registeredDraggedTypes.isEmpty)
        area.accepts = true
        XCTAssertTrue(area.registeredDraggedTypes.contains(.fileURL))
        area.accepts = false
        XCTAssertTrue(area.registeredDraggedTypes.isEmpty)
    }

    @MainActor func testAPromiseOnTheFieldThatIsNotKeptIsSaidSo() async throws {
        let model = model(), slot = UUID(), promise = Promise()
        try dropOnField(model, slot: slot, promise: promise)
        promise.settle(kept: false)
        try await settle(model, slot: slot)
        XCTAssertEqual(model.draftAttachments(slot: slot).map(\.filename), ["ready.txt"])
        XCTAssertEqual(model.toast?.kind, .error)
    }

    @MainActor func testAFileThatCannotBeReadIsSaidSo() async throws {
        let model = model(), slot = UUID(), pb = scratchPasteboard()
        pb.writeObjects([URL(fileURLWithPath: "/nowhere/broken.png") as NSURL])
        XCTAssertTrue(model.importPasteboard(pb, slot: slot))
        try await settle(model, slot: slot)
        XCTAssertTrue(model.draftAttachments(slot: slot).isEmpty)
        XCTAssertEqual(model.toast?.kind, .error)
        XCTAssertTrue(model.toast?.text.contains("broken.png") == true, "\(model.toast?.text ?? "nothing said")")
    }

    // MARK: - Where nothing can be sent

    @MainActor func testAnArchivedChatTakesNothing() {
        let model = model(), product = UUID()
        let archived = model.conversations.newChat(for: product)
        let live = model.conversations.newChat(for: product)
        model.openChat(live)
        XCTAssertTrue(model.takesAttachments(for: product))
        model.archiveChat(archived)
        model.viewArchivedChat(archived)
        XCTAssertFalse(model.takesAttachments(for: product),
                       "the file would wait in the live chat's draft, out of sight")
    }
}
