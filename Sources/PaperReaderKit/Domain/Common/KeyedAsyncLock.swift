import Foundation

/// Per-key FIFO async mutex with independent task cancellation.
/// Resumes continuations strictly outside the lock to prevent reentrancy deadlocks.
final class KeyedAsyncLock<Key: Hashable & Sendable>: @unchecked Sendable {
    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Void, any Error>
    }

    private enum AcquireDecision { case cancel, immediate, queued }

    private let lock = NSLock()
    private var waiters: [Key: [Waiter]] = [:]

    func acquire(_ key: Key) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let decision: AcquireDecision
                lock.lock()
                if Task.isCancelled {
                    decision = .cancel
                } else if waiters[key] == nil {
                    waiters[key] = []
                    decision = .immediate
                } else {
                    waiters[key]?.append(Waiter(id: id, continuation: continuation))
                    decision = .queued
                }
                lock.unlock()
                switch decision {
                case .cancel: continuation.resume(throwing: CancellationError())
                case .immediate: continuation.resume()
                case .queued: break
                }
            }
        } onCancel: {
            self.cancelWaiter(id, for: key)
        }
    }

    private func cancelWaiter(_ id: UUID, for key: Key) {
        lock.lock()
        let removed: Waiter?
        if let index = waiters[key]?.firstIndex(where: { $0.id == id }) {
            removed = waiters[key]?.remove(at: index)
        } else {
            removed = nil
        }
        lock.unlock()
        removed?.continuation.resume(throwing: CancellationError())
    }

    func release(_ key: Key) {
        lock.lock()
        let next: Waiter?
        if waiters[key]?.isEmpty == false {
            next = waiters[key]?.removeFirst()
        } else {
            waiters.removeValue(forKey: key)
            next = nil
        }
        lock.unlock()
        next?.continuation.resume()
    }
}
