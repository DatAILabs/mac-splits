import Foundation
import QuartzCore

/// Asks the questions a drag has at its start (which window is under the pointer, where that window is) off the main
/// thread, one at a time and in the order asked, and hands each answer back on the main thread.
///
/// The app under the pointer is the one that answers, and on the main thread a busy one held everything Splits draws
/// until it did: 231 times in the recordings of 30 November, 80 ms at the median, 702 ms at worst.
final class DragLookQueue {
    /// How one question went, for the recording.
    struct Timing {
        /// Seconds the question waited for an earlier one, took to answer, and then waited for the main thread.
        let queued: TimeInterval
        let worked: TimeInterval
        let delivered: TimeInterval
        /// Whether it was asked on the main thread, which it never should be.
        let onMainThread: Bool
    }

    private let queue = DispatchQueue(label: "us.taur.splits.drag-look", qos: .userInteractive)
    /// Presses and releases of the button so far. Read and written on the main thread only.
    private var changes = 0

    /// The button was pressed or let go: every question still out belongs to a drag that is over.
    func supersede() { changes += 1 }

    /// Runs `work` off the main thread, then `then` on it with the answer and whether the button has been pressed or let
    /// go since the question was asked. Called on the main thread; returns at once.
    func ask<Answer>(_ work: @escaping () -> Answer, then: @escaping (Answer, Timing, _ superseded: Bool) -> Void) {
        let change = changes
        let asked = CACurrentMediaTime()
        queue.async { [weak self] in
            let began = CACurrentMediaTime()
            let onMainThread = Thread.isMainThread
            let answer = work()
            let ended = CACurrentMediaTime()
            DispatchQueue.main.async {
                guard let self else { return }
                let timing = Timing(queued: began - asked, worked: ended - began, delivered: CACurrentMediaTime() - ended, onMainThread: onMainThread)
                then(answer, timing, self.changes != change)
            }
        }
    }
}
