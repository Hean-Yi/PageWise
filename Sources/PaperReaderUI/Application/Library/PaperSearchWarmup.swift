import Foundation
import PaperReaderKit

/// One low-priority worker per open library. Rapid imports coalesce by ID without retaining the reader.
@MainActor
final class PaperSearchWarmup {
    let index: LibraryAgentSearchIndex

    init(
        root: URL, encoder: (any SemanticTextEncoder)? = nil, minimumScore: Float? = nil
    ) {
        index = LibraryAgentSearchIndex(root: root, encoder: encoder, minimumScore: minimumScore)
    }
    private var pending: [UUID: Paper] = [:]
    private var activeBatch: [UUID: Paper] = [:]
    private(set) var worker: Task<Void, Never>?

    func enqueue(_ papers: [Paper]) {
        for paper in papers { pending[paper.id] = paper }
        start()
    }

    func discard(_ id: UUID) async {
        pending[id] = nil
        if activeBatch.removeValue(forKey: id) != nil {
            worker?.cancel()
            worker = nil
            // Re-queue remaining papers from the interrupted batch so they are not dropped.
            for (paperID, paper) in activeBatch where pending[paperID] == nil {
                pending[paperID] = paper
            }
            activeBatch.removeAll(keepingCapacity: true)
        }
        await index.discard(id)
        start()
    }

    private func takeBatch() -> [Paper] {
        guard !pending.isEmpty else { return [] }
        let batch = pending
        pending.removeAll(keepingCapacity: true)
        activeBatch = batch
        return Array(batch.values)
    }

    private func start() {
        guard worker == nil, !pending.isEmpty else { return }
        worker = Task(priority: .utility) { [weak self, index] in
            while !Task.isCancelled, let batch = self?.takeBatch(), !batch.isEmpty {
                try? await index.prepareBatchIfAbsent(batch)
                if !Task.isCancelled {
                    self?.activeBatch.removeAll(keepingCapacity: true)
                }
            }
            if !Task.isCancelled {
                self?.activeBatch.removeAll(keepingCapacity: true)
                try? await index.warmVectors()
                guard !Task.isCancelled else { return }
                self?.worker = nil
                self?.start()
            }
        }
    }

    deinit { worker?.cancel() }
}
