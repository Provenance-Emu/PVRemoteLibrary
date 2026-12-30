import Foundation
import Observation

/// Serial downloads. A job may stage files and import them, but must never start a game.
/// Keep one queue per library account. Only restore IDs after resolving them against
/// that account's current catalogue. No credentials or download URLs are serialized here.
@MainActor
@Observable
public final class LibraryDownloadQueue {
    public typealias Operation = @MainActor (Job) async throws -> Void

    @MainActor
    public final class Job {
        public let id: String
        fileprivate weak var queue: LibraryDownloadQueue?
        fileprivate init(id: String, queue: LibraryDownloadQueue) {
            self.id = id
            self.queue = queue
        }

        public func report(_ progress: FetchProgress) {
            guard let queue, queue.current === self, !queue.isCancelling,
                  queue.states[id] != .importing else { return }
            switch progress {
            case .preparing: break
            case .downloadingIndeterminate:
                if queue.states[id] == .queued { queue.update(id, .downloadingIndeterminate) }
            case .downloading(let value):
                guard value.isFinite, queue.states[id] != .verifying else { return }
                if case .downloading(let last) = queue.states[id], last >= value { return }
                queue.update(id, .downloading(min(1, max(0, value))))
            case .verifying: queue.update(id, .verifying)
            }
        }

        /// Commit boundary. An import must finish before another writer gets the slot.
        public func beginImport() throws {
            try Task.checkCancellation()
            guard let queue, queue.current === self, !queue.isCancelling else { throw CancellationError() }
            queue.update(id, .importing)
        }
    }

    public private(set) var pending: [String] = []
    public private(set) var states: [String: TransferState] = [:]
    public private(set) var isPaused = false
    public private(set) var isCancelling = false
    public var activeID: String? { current?.id }
    private var current: Job?
    @ObservationIgnored private var operations: [String: Operation] = [:]
    @ObservationIgnored private var worker: Task<Void, Never>?

    @ObservationIgnored var onChange: ((String, TransferState?) -> Void)?

    public init() {}

    private func update(_ id: String, _ state: TransferState?) {
        guard states[id] != state else { return }
        states[id] = state
        onChange?(id, state)
    }

    /// Save these source-scoped IDs in the host's existing account store.
    /// Never replay an import whose commit status might be unknown.
    public var recoverableIDs: [String] {
        guard let id = activeID, !isCancelling, states[id] != .importing else { return pending }
        return [id] + pending
    }

    /// Waits for the current batch, stopping at a pause or an empty queue.
    public func waitUntilIdle() async {
        while let worker { await worker.value }
    }

    /// Resolve against the current account. A missing game is never fetched by URL.
    public func restore(_ ids: [String], resolve: (String) -> Operation?) {
        for id in ids where operations[id] == nil {
            if let operation = resolve(id) { enqueue(id: id, operation: operation) }
        }
    }

    public func enqueue(id: String, operation: @escaping Operation) {
        guard operations[id] == nil else { return }
        operations[id] = operation
        schedule(id)
    }

    public func retry(_ id: String) {
        guard case .failed = states[id], operations[id] != nil else { return }
        schedule(id)
    }

    public func makeNext(_ id: String) {
        guard let index = pending.firstIndex(of: id) else { return }
        pending.remove(at: index)
        pending.insert(id, at: 0)
    }

    /// Inactivity stops new work. Leave a background-capable download alone.
    public func pause() { isPaused = true }
    public func resume() {
        isPaused = false
        startNext()
    }

    public func cancel(_ id: String) {
        if id == activeID {
            guard states[id] != .importing else { return }
            isCancelling = true
            worker?.cancel()
        } else {
            pending.removeAll { $0 == id }
            discard(id)
        }
    }

    public func cancelAll() {
        for id in Array(operations.keys) { cancel(id) }
    }

    private func discard(_ id: String) {
        update(id, nil)
        operations[id] = nil
    }

    private func schedule(_ id: String) {
        update(id, .queued)
        pending.append(id)
        startNext()
    }

    private func startNext() {
        guard !isPaused, current == nil, let id = pending.first, let work = operations[id] else { return }
        pending.removeFirst()
        let job = Job(id: id, queue: self)
        current = job
        worker = Task { [weak self] in
            do {
                try Task.checkCancellation()
                try await work(job)
                self?.finish(job, error: nil)
            } catch {
                self?.finish(job, error: error)
            }
        }
    }

    private func finish(_ job: Job, error: Error?) {
        guard current === job else { return }
        if let error, !isCancelling {
            // A system interruption is retryable. A user cancellation is final.
            update(job.id, .failed(error.localizedDescription))
        } else {
            discard(job.id)
        }
        worker = nil
        current = nil
        isCancelling = false
        startNext()
    }
}
