import AppKit
import SwiftUI
import XCTest
@testable import Bulava

/// The motion of a running step, of «Night Shift is working» and of a task's current step is Core
/// Animation's (`LayerMotion`): it runs in a window with motion on, and not without either.
nonisolated final class LayerMotionTests: XCTestCase {

    @MainActor
    private func shape(in view: LayerMotionView) -> CAShapeLayer? {
        view.layer?.sublayers?.compactMap { $0 as? CAShapeLayer }.first
    }

    @MainActor
    func testItMovesInAWindowAndStandsStillWithoutMotion() throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 60, height: 60),
                              styleMask: [.borderless], backing: .buffered, defer: true)
        for kind: LayerMotion.Kind in [.breathe(low: 0.35), .ring(scale: 2.4, opacity: 0.5, lineWidth: 1.5),
                                        .spin(length: 0.28, lineWidth: 1.6, period: 1.6)] {
            let view = LayerMotionView(frame: NSRect(x: 0, y: 0, width: 20, height: 20))
            view.configure(kind: kind, color: Palette.green, size: 10, moving: true)
            let layer = try XCTUnwrap(shape(in: view))
            XCTAssertNil(layer.animation(forKey: "layer.motion"), "\(kind): out of a window, nothing runs")

            window.contentView?.addSubview(view)
            XCTAssertNotNil(layer.animation(forKey: "layer.motion"), "\(kind): in a window, it moves")
            XCTAssertEqual(layer.animation(forKey: "layer.motion")?.repeatCount, .infinity)
            XCTAssertEqual(layer.frame.width, 10)

            view.configure(kind: kind, color: Palette.green, size: 10, moving: false)
            XCTAssertNil(layer.animation(forKey: "layer.motion"), "\(kind): Reduce Motion stops it")
            view.removeFromSuperview()
        }
    }
}
