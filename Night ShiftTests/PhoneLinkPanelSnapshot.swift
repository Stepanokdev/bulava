import XCTest
import SwiftUI
@testable import Bulava

/// Pictures of the phone panel, for looking at — not a pixel comparison.
///
/// Skipped unless `BULAVA_SNAPSHOT_DIR` names a folder. Then it renders the panel as it looks with
/// no phone paired and with one, asked about other networks, allowed and not, in light and dark,
/// into that folder. `BULAVA_LINK_RELAY` decides whether it finds the link server.
nonisolated final class PhoneLinkPanelSnapshot: XCTestCase {

    @MainActor
    func testRenderThePanel() async throws {
        guard let out = ProcessInfo.processInfo.environment["BULAVA_SNAPSHOT_DIR"], !out.isEmpty else {
            throw XCTSkip("Set BULAVA_SNAPSHOT_DIR to render the phone panel.")
        }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bulava-panel-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        setenv("BULAVA_STATE_DIR", dir.path, 1)
        defer { unsetenv("BULAVA_STATE_DIR"); try? FileManager.default.removeItem(at: dir) }

        let model = AppModel()
        model.mobileLink.preferredPort = 0
        model.mobileLink.attach(model, allowInTests: true)
        model.mobileLink.beginPairing()
        for _ in 0..<100 {
            if case .listening = model.mobileLink.serverState { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        try render(model, name: "panel-no-phone", out: out)

        _ = model.mobileLink.devices.register(name: "Ivan’s iPhone", platform: "ios", appVersion: "1.0")
        model.mobileLink.beginPairing()
        try await Task.sleep(for: .seconds(4))
        try render(model, name: "panel-paired", out: out)
        try render(model, name: "panel-paired-whole", out: out, height: 1000)
        model.runningOnBattery = true
        try render(model, name: "panel-battery", out: out)
        model.runningOnBattery = false
        model.mobileLink.setRemoteAccess(false)
        try render(model, name: "panel-off", out: out)
        model.mobileLink.shutdown()

        // As a Mac that had phones before there was anything to ask.
        try FileManager.default.removeItem(at: dir.appendingPathComponent("mobile-link/remote.json"))
        let older = AppModel()
        older.mobileLink.preferredPort = 0
        older.mobileLink.attach(older, allowInTests: true)
        older.mobileLink.beginPairing()
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(older.mobileLink.remoteAccess, .ask)
        try render(older, name: "panel-ask", out: out)
        older.mobileLink.shutdown()
        model.mobileLink.shutdown()
    }

    @MainActor
    private func render(_ model: AppModel, name: String, out: String, height: CGFloat = 580) throws {
        for (suffix, appearance, scheme) in [("light", NSAppearance.Name.aqua, ColorScheme.light),
                                             ("dark", .darkAqua, .dark)] {
            let view = PhoneLinkPanel()
                .environment(model)
                .environment(\.colorScheme, scheme)
            // A window of its own, off screen: what scrolls is not drawn by ImageRenderer.
            let host = NSHostingView(rootView: view.environment(\.phonePanelHeight, height))
            host.frame = NSRect(x: 0, y: 0, width: 372, height: height)
            let window = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: appearance)
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.3))
            let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]), "the panel did not render")
            try png.write(to: URL(fileURLWithPath: out).appendingPathComponent("\(name)-\(suffix).png"))
        }
    }
}
