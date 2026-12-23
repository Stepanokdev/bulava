import Foundation

/// Work requested by scroll geometry and lazy row appearance must not change SwiftUI's graph
/// during AppKit's current layout pass. A fresh main-queue turn is the boundary; a Task that
/// executes inline on the main actor or just `withAnimation` is not a deferral.
@MainActor
final class DeferredConversationLayoutActions {
    enum Key: Equatable { case bottom, earlierPage }
    private struct Pending {
        var key: Key?
        var action: @MainActor () -> Void
    }
    private var pending: [Pending] = []
    private var scheduled = false
    private var generation = 0

    /// Unkeyed geometry/phase readings retain their order. Keyed effects only need the latest
    /// request (e.g. several chunks growing the tail before the next layout).
    func enqueue(key: Key? = nil, _ action: @escaping @MainActor () -> Void) {
        if let key, let index = pending.firstIndex(where: { $0.key == key }) {
            pending.remove(at: index)
        }
        pending.append(Pending(key: key, action: action))
        guard !scheduled else { return }
        scheduled = true
        let expected = generation
        DispatchQueue.main.async { [weak self] in
            self?.drain(generation: expected)
        }
    }

    /// A chat change or an unmounted view must not let a pending proxy scroll land in another
    /// thread. The token also protects work already dispatched to the main queue.
    func cancelAll() {
        generation += 1
        pending.removeAll()
        scheduled = false
    }

    private func drain(generation expected: Int) {
        guard generation == expected else { return }
        // Apply the geometry/phase readings before issuing any scroll or pagination effect.
        // The user's last scroll phase in this display cycle must win over a queued tail jump.
        let batch = pending.filter { $0.key == nil } + pending.filter { $0.key != nil }
        pending.removeAll()
        scheduled = false
        for item in batch {
            guard generation == expected else { return }
            // Work requested by a callback goes into another batch, not this one.
            item.action()
        }
    }
}
