import AppKit
import UniformTypeIdentifiers

/// What a pasteboard — the clipboard, or a drag — is carrying that a message can take as an
/// attachment.
///
/// Every item is read once, whatever number of forms it comes in: a copied image file is a URL, a
/// picture and a name at the same time, and it is one attachment.
nonisolated enum AttachmentPasteboard {

    struct Item {
        /// The file itself, when there is one. It wins over the picture of it.
        var file: URL?
        var image: Image?
    }

    struct Image {
        var data: Data
        var type: UTType
        var name: String?
    }

    /// Whether there is anything to attach. Reads types and at most the words, never the pixels:
    /// AppKit asks this for the state of the Paste menu item and at the start of every drag.
    static func hasAttachments(_ pasteboard: NSPasteboard) -> Bool {
        let types = pasteboard.types ?? []
        if types.contains(where: isFile) { return true }
        guard types.contains(where: isPicture) || types.contains(.rtfd) else { return false }
        return !carriesWords(pasteboard)
    }

    /// The same for a drag, which can also promise a file it will write when it is let go.
    static func dragHasAttachments(_ pasteboard: NSPasteboard, overText: Bool = false) -> Bool {
        hasAttachments(pasteboard)
            || (pasteboard.types ?? []).contains { isPromise($0) || isPicture($0) } && (overText || !carriesWords(pasteboard))
    }

    static func items(_ pasteboard: NSPasteboard) -> [Item] {
        guard takesItems(pasteboard) else { return [] }
        let items = eachItem(pasteboard).compactMap { $0 }
        if !items.isEmpty { return items }
        return (pasteboard.data(forType: .rtfd).map(embeddedImages) ?? []).map { Item(image: $0) }
    }

    /// One answer for every file or picture on the pasteboard, in order: `nil` for the one that is
    /// only promised and cannot be read from here yet.
    static func eachItem(_ pasteboard: NSPasteboard, overText: Bool = false) -> [Item?] {
        guard overText || takesItems(pasteboard) else { return [] }
        return candidates(pasteboard).map { item in
            let file = fileURL(of: item)
            // The picture is what is left when the file has gone since it was copied.
            let missing = file.map { !FileManager.default.fileExists(atPath: $0.path) } ?? true
            let image = missing ? image(of: item) : nil
            return file == nil && image == nil ? nil : Item(file: file, image: image)
        }
    }

    /// The files a drag only promises, each in the place of its item in `eachItem`.
    static func promises(_ pasteboard: NSPasteboard) -> [NSFilePromiseReceiver?] {
        let promised = candidates(pasteboard).map { $0.types.contains(where: isPromise) }
        let receivers = pasteboard.readObjects(forClasses: [NSFilePromiseReceiver.self]) as? [NSFilePromiseReceiver] ?? []
        guard receivers.count == promised.filter({ $0 }).count else { return promised.map { _ in nil } }
        var rest = receivers[...]
        return promised.map { $0 ? rest.popFirst() : nil }
    }

    private static func candidates(_ pasteboard: NSPasteboard) -> [NSPasteboardItem] {
        (pasteboard.pasteboardItems ?? []).filter { item in
            item.types.contains { isFile($0) || isPicture($0) || isPromise($0) }
        }
    }

    /// A file is always meant; a picture only when it is not a rendering of the words beside it.
    private static func takesItems(_ pasteboard: NSPasteboard) -> Bool {
        (pasteboard.pasteboardItems ?? []).contains { fileURL(of: $0) != nil } || !carriesWords(pasteboard)
    }

    /// Whether the text on the pasteboard is what was copied, and any picture beside it only a
    /// rendering of it — cells from a spreadsheet, a paragraph from Word.
    ///
    /// Safari puts the address of a copied picture next to it as text, and Notes a placeholder
    /// character: neither is something he wrote.
    static func carriesWords(_ pasteboard: NSPasteboard) -> Bool {
        let text = (pasteboard.string(forType: .string) ?? "")
            .replacingOccurrences(of: "\u{FFFC}", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return false }
        if text.contains(where: \.isWhitespace) { return true }
        return !["http://", "https://", "file://", "data:", "blob:"].contains { text.lowercased().hasPrefix($0) }
    }

    /// What a drop area for attachments asks AppKit to be told about.
    static let draggedTypes: [NSPasteboard.PasteboardType] =
        [.fileURL, .pdf, .rtfd] + (NSImage.imageTypes + NSFilePromiseReceiver.readableDraggedTypes).map { .init($0) }

    /// The kinds of drag a text field has no use for of its own: files, pictures, promises of a file.
    static func isAttachmentType(_ type: NSPasteboard.PasteboardType) -> Bool {
        if isFile(type) || isPicture(type) || isPromise(type) || type == .rtfd { return true }
        let raw = type.rawValue
        return raw.contains("0x6D6F6F76") // 'moov'
            || raw.hasPrefix("dyn.")
    }

    // MARK: - One item

    private static func isFile(_ type: NSPasteboard.PasteboardType) -> Bool {
        type == .fileURL || type.rawValue == "NSFilenamesPboardType"
    }

    private static func isPromise(_ type: NSPasteboard.PasteboardType) -> Bool {
        type.rawValue.localizedCaseInsensitiveContains("promise")
    }

    private static func isPicture(_ type: NSPasteboard.PasteboardType) -> Bool {
        if type == .png || type == .tiff || type == .pdf { return true }
        if ["NeXT TIFF v4.0 pasteboard type", "Apple PNG pasteboard type", "Apple PDF pasteboard type",
            "Apple PICT pasteboard type"].contains(type.rawValue) { return true }
        return UTType(type.rawValue)?.conforms(to: .image) == true
    }

    private static func fileURL(of item: NSPasteboardItem) -> URL? {
        guard let string = item.string(forType: .fileURL), let url = URL(string: string), url.isFileURL
        else { return nil }
        // Finder hands over a reference (file:///.file/id=…); the name is in the path.
        return (url as NSURL).filePathURL ?? url
    }

    /// The picture an item carries, in the best form it offers.
    ///
    /// A screenshot reaches the clipboard as TIFF, and nothing downstream opens a TIFF: it is
    /// re-encoded. A photo's own JPEG goes ahead of that, or a 3 MB photo becomes a 30 MB PNG.
    private static func image(of item: NSPasteboardItem) -> Image? {
        let name = AppModel.pasteboardName(from: item)
        for type in [UTType.png, .jpeg, .gif, .webP] {
            if let data = item.data(forType: .init(type.identifier)), !data.isEmpty {
                return Image(data: data, type: type, name: name)
            }
        }
        for type in item.types where isPicture(type) {
            if let data = item.data(forType: type), let png = pngData(from: data) {
                return Image(data: png, type: .png, name: name)
            }
        }
        return nil
    }

    /// PNG bytes from a picture in any form macOS can draw.
    static func pngData(from data: Data) -> Data? {
        let rep = NSBitmapImageRep(data: data)
            ?? NSImage(data: data)?.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:))
        return rep?.representation(using: .png, properties: [:])
    }

    /// Notes and Mail copy a picture as a document with the picture inside it.
    private static func embeddedImages(in rtfd: Data) -> [Image] {
        guard let text = NSAttributedString(rtfd: rtfd, documentAttributes: nil) else { return [] }
        var images: [Image] = []
        text.enumerateAttribute(.attachment, in: NSRange(location: 0, length: text.length)) { value, _, _ in
            guard let file = (value as? NSTextAttachment)?.fileWrapper, file.isRegularFile,
                  let data = file.regularFileContents else { return }
            let name = file.preferredFilename
            let type = name.flatMap { UTType(filenameExtension: ($0 as NSString).pathExtension) }
            if let type, [.png, .jpeg, .gif, .webP].contains(type) {
                images.append(Image(data: data, type: type, name: name))
            } else if let png = pngData(from: data) {
                images.append(Image(data: png, type: .png,
                                    name: name.map { ($0 as NSString).deletingPathExtension }))
            }
        }
        return images
    }
}
