import Foundation
import Testing
@testable import PVRemoteLibrary

@MainActor
struct LibraryDownloadQueueTests {
    @Test func reorderDeduplicateCancelAndResume() async {
        let queue = LibraryDownloadQueue()
        var ran: [String] = []
        queue.pause()
        for id in ["a", "b", "c", "a"] {
            queue.enqueue(id: id) { job in ran.append(job.id) }
        }
        queue.makeNext("c")
        queue.cancel("b")
        #expect(queue.recoverableIDs == ["c", "a"])
        queue.resume()
        #expect(queue.activeID == "c")
        queue.pause()
        await queue.waitUntilIdle()
        #expect(ran == ["c"])
        queue.resume()
        await queue.waitUntilIdle()
        #expect(ran == ["c", "a"])
        #expect(queue.states.isEmpty)
    }

    @Test func interruptedDownloadRetriesWithoutLateProgressOrImportReplay() async {
        let queue = LibraryDownloadQueue()
        var old: LibraryDownloadQueue.Job?
        queue.enqueue(id: "a") { job in
            if old == nil {
                old = job
                throw URLError(.cancelled)
            }
            job.report(.downloading(0.7))
            old?.report(.verifying)
            job.report(.downloading(0.2))
            #expect(queue.states["a"] == .downloading(0.7))
            try job.beginImport()
            queue.cancelAll()
            #expect(!Task.isCancelled)
            #expect(queue.recoverableIDs.isEmpty)
        }
        await queue.waitUntilIdle()
        guard case .failed = queue.states["a"] else { Issue.record("Missing retry"); return }
        queue.retry("a")
        await queue.waitUntilIdle()
        #expect(queue.states.isEmpty)
    }

    @Test func restoreOnlyResolvedIDsOnce() async {
        let queue = LibraryDownloadQueue()
        var completed: [String] = []
        queue.restore(["gone", "one", "one", "two"]) { id in
            guard id != "gone" else { return nil }
            return { job in completed.append(job.id) }
        }
        await queue.waitUntilIdle()
        #expect(completed == ["one", "two"])
    }

    @Test func cancelledWorkDoesNotImportOrBlockTheNextDownload() async {
        let queue = LibraryDownloadQueue()
        var finished = false
        queue.enqueue(id: "first") { job in
            queue.cancel("first")
            try job.beginImport()
            Issue.record("Cancelled job began importing")
        }
        queue.enqueue(id: "next") { _ in finished = true }
        await queue.waitUntilIdle()
        #expect(finished)
        #expect(queue.states.isEmpty)
    }
}
