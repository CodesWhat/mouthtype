import Foundation

/// What a write did with a plan.
package enum SyncWriteResult: Sendable {
    /// Something had changed since the plan was made, so nothing was written. This is what was read just now.
    case stale(SyncLocalState)
    case wrote(Set<SyncID>)
}

/// What one runner syncs: stores that share a memory file and a way of keeping others out while they're checked and written.
/// The runner alone reads and saves the memory.
package protocol SyncArea: Sendable {
    var memoryFileName: String { get }

    /// What's here now. Nil when `memory` was saved about stores that have since been erased, so it has to be deleted and the
    /// next merge is a first sync.
    nonisolated(nonsending) func read(_ memory: SyncMemory, step: @Sendable (SyncRunner.Step) throws -> Void) async throws -> SyncLocalState?

    /// Reads again, checks that `plan` still applies and makes its writes, with nothing able to come between.
    nonisolated(nonsending) func write(_ plan: SyncPlan, step: @Sendable (SyncRunner.Step) throws -> Void) async throws -> SyncWriteResult

    /// For a reset: runs `deleteMemory`, then removes what's noted beside the memory.
    func discardMarkers(after deleteMemory: () throws -> Void) throws
}
