import SwiftUI
import AppKit

// Off-device proof for the Live Activity's faces: what they say in each state, and that nothing is
// clipped at the sizes the system gives — the Lock Screen (~160pt high), a Mac's menu bar strip
// (408 x 60), an Apple Watch (152 x 60). NATURAL heights are measured with NSHostingView.fittingSize
// (width fixed, height free), and an overflowing layout must be reported, or the check has no teeth.
//
// usage: harness <out dir> [language tag for the frames' names]

let LOCK = CGSize(width: 360, height: 160)
let out = URL(fileURLWithPath: CommandLine.arguments[1])
let tag = CommandLine.arguments.count > 2 ? CommandLine.arguments[2] : "x"

func line(_ t: String, _ p: String, _ ago: Double? = nil, _ outcome: String? = nil) -> LiveBox.Line {
    .init(title: t, product: p, sinceMs: ago.map { Int64((Date().timeIntervalSince1970 - $0) * 1000) }, outcome: outcome)
}
func box(_ running: [LiveBox.Line], ended: [LiveBox.Line] = [], over: Bool = false, count: Int? = nil) -> LiveBox {
    LiveBox(running: Array(running.prefix(3)), count: count ?? running.count, ended: ended, over: over, productID: nil, chatID: nil)
}
let work = [line("Why does the export button stay grey", "Narada", 754), line("Import speed on big files", "Harbor Mobile", 3_100),
            line("Weekly SEO digest", "Bulava", 190), line("Android release build", "Night Shift", 60), line("Privacy page", "Ledger", 30)]
let at = Int64(Date().timeIntervalSince1970)

let faces: [(String, ShiftFace)] = [
    ("one", ShiftFace(names: box([work[0]]), working: 1, waiting: 2, stale: false, at: at)),
    ("five", ShiftFace(names: box(work), working: 5, waiting: 1, ready: 2, stale: false, at: at)),
    ("limit", ShiftFace(names: box([line("Import speed on big files", "Harbor Mobile", 3_100, "paused")]), working: 0, stale: false, at: at)),
    ("idle-ended", ShiftFace(names: box([], ended: [line("Import speed on big files", "Harbor Mobile", nil, "attention"),
                                                  line("Weekly SEO digest", "Bulava", nil, "failed"),
                                                  line("Privacy page", "Ledger", nil, "done")], over: true),
                             working: 0, waiting: 1, stale: false, at: at)),
    ("idle-bare", ShiftFace(names: nil, working: 0, stale: false)),
    ("quiet", ShiftFace(names: box([work[0]]), working: 1, waiting: 2, stale: true, at: at - 1_900)),
    ("quiet-old-relay", ShiftFace(names: nil, working: 1, stale: true)),
    ("quiet-paused", ShiftFace(names: nil, working: 0, waiting: 1, stale: true, at: at - 1_900)),
    ("counts", ShiftFace(names: nil, working: 2, waiting: 3, ready: 1, stale: false, at: at)),
    ("counts-old-relay", ShiftFace(names: nil, working: 1, stale: false)),
]

@MainActor func natural(_ v: some View, width: CGFloat) -> CGFloat {
    let host = NSHostingView(rootView: AnyView(v.frame(width: width)))
    host.layoutSubtreeIfNeeded()
    return host.fittingSize.height
}
@MainActor func frame(_ v: some View, _ size: CGSize) -> some View {
    v.frame(width: size.width, height: size.height).background(Palette.field).clipShape(RoundedRectangle(cornerRadius: 18))
}
var failed = false
@MainActor func require(_ ok: Bool, _ what: String) {
    if !ok { failed = true; print("  FAIL \(what)") }
}

MainActor.assumeIsolated {
    require(!String(localized: "live.idle").hasPrefix("live."), "translations are loaded")

    // What each may claim. Nothing running, or no word from the Mac, never reads as work.
    func state(_ name: String) -> ShiftFace.State { faces.first { $0.0 == name }!.1.state }
    require(state("one") == .working(1) && state("five") == .working(5) && state("counts") == .working(2), "work is counted")
    require(state("limit") == .paused, "waiting for a limit is not work")
    require(state("idle-ended") == .idle && state("idle-bare") == .idle, "nothing running says so")
    require(state("quiet") == .quiet && state("quiet-old-relay") == .quiet, "a Mac gone quiet is not working")
    require(ShiftFace(names: box([], over: true), working: 0, stale: true).state == .idle, "an ended stretch does not go stale")
    require(ShiftFace(names: box([work[0], line("x", "y", 1, "paused")]), working: 1, stale: false).state == .working(1),
            "a paused piece is not among those that work")
    let held = (1...4).map { line("Held \($0)", "Narada", 60, "paused") }
    require(ShiftFace(names: box(held), working: 0, stale: false).state == .paused, "four on one limit are none at work")
    require(ShiftFace(names: box(work + held), working: 5, stale: false).state == .working(5), "five at work and four on a limit are five")
    require(ShiftFace(names: box([work[0]] + held), working: 1, stale: false).state == .working(1), "one at work beside four on a limit is one")
    for heard in [at, nil] {
        require(ShiftFace(names: nil, working: 0, stale: true, at: heard).state == .quiet, "no names, nothing at work, no word: quiet, not idle")
        require(ShiftFace(names: box(held), working: 0, stale: true, at: heard).state == .quiet, "paused work goes quiet too")
    }

    for (name, face) in faces {
        let one = natural(LockScreenShift(face: face).content(maxRows: 0, extras: false), width: 332)
        require(one <= 48, "\(name): the single line is \(one)pt")
        let strip = natural(SmallShift(face: face), width: 380)
        require(strip <= 48, "\(name): the Mac strip needs \(strip)pt of 48")
        let watch = natural(SmallShift(face: face), width: 132)
        require(watch <= 48, "\(name): the watch card needs \(watch)pt of 48")
    }
    let tall = natural(LockScreenShift(face: ShiftFace(names: LiveBox(running: work + work, count: 10, ended: [], over: false), working: 10, stale: false)).content(maxRows: 10), width: 332)
    require(tall > LOCK.height, "ten rows (\(tall)pt) must read as too tall, or this check cannot see an overflow")

    // Frames for the eye: every state at every size.
    let heights = faces.map { min(LOCK.height, natural(LockScreenShift(face: $0.1), width: LOCK.width)) }
    let sheet = VStack(alignment: .leading, spacing: 14) {
        ForEach(faces.indices, id: \.self) { i in
            let (name, face) = faces[i]
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: name).font(.caption).foregroundStyle(.gray)
                HStack(alignment: .top, spacing: 14) {
                    frame(LockScreenShift(face: face), CGSize(width: 360, height: heights[i]))
                    frame(LockScreenShift(face: face), CGSize(width: 408, height: 60))
                    frame(SmallShift(face: face).padding(.horizontal, 10).padding(.vertical, 6), CGSize(width: 152, height: 60))
                    frame(SmallShift(face: face).padding(.horizontal, 10).padding(.vertical, 6), CGSize(width: 190, height: 80))
                }
            }
        }
    }
    .padding(20).background(Color.black).environment(\.colorScheme, .dark)
    let r = ImageRenderer(content: sheet); r.scale = 2
    if let image = r.nsImage, let tiff = image.tiffRepresentation,
       let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
        try! png.write(to: out.appendingPathComponent("live-\(tag).png"))
    } else { require(false, "the sheet renders") }
    print(failed ? "MAC-LAYOUT \(tag): FAIL" : "MAC-LAYOUT \(tag): PASS")
    exit(failed ? 1 : 0)
}
