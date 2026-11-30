import Foundation
import SwiftData

/// In-memory admission for contexts sharing one library container. Connect and incomplete disk
/// rebuilds invalidate cached HEAD knowledge even when HEAD stays unchanged. Registry keys are
/// weak; values may linger until NSMapTable cleans up. No marker enters SwiftData or the synced store.
final class StoreIngestState {
    private static let registryLock = NSLock()
    private static let registry = NSMapTable<ModelContainer, StoreIngestState>(
        keyOptions: [.weakMemory, .objectPointerPersonality], valueOptions: .strongMemory)
    let lock = NSLock()
    var renameHolds: [String: RenameHold] = [:]
    private var pending = false
    private var ingestedHead: String?
    private struct QueuedEdit {
        let id: UUID
        var change: ManifestChange
        let categoryWindow: UUID?
    }
    private var edits: [QueuedEdit] = []
    private var preservedPeers: Set<String> = []
    private var refused: [(id: UUID, projection: RefusedManifestProjection)] = []

    static func shared(for container: ModelContainer) -> StoreIngestState {
        registryLock.lock()
        defer { registryLock.unlock() }
        if let state = registry.object(forKey: container) { return state }
        let state = StoreIngestState()
        registry.setObject(state, forKey: container)
        return state
    }

    var needsRebuild: Bool {
        lock.lock()
        defer { lock.unlock() }
        return pending
    }

    func requiresRebuild(at head: GitHeadStamp.State) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        switch head {
        case .noRepository, .unborn: return pending
        case .unreadable: return true
        case let .resolved(value): return pending || ingestedHead == nil || value != ingestedHead
        }
    }

    /// The caller verified the commit against its cycle-owned outputs under sync.lock.
    /// Unseen changes leave the old HEAD recorded without marking ingestion incomplete.
    func recordLocalCommit(from parent: String?, to head: String?) {
        lock.lock()
        defer { lock.unlock() }
        guard !pending, let parent, parent == ingestedHead else { return }
        ingestedHead = head
    }

    /// Launch has already validated this stamp under sync.lock. Do not clear a failed ingest.
    func seedHead(_ head: String?) {
        lock.lock()
        defer { lock.unlock() }
        if !pending { ingestedHead = head }
    }

    func enqueue(_ change: ManifestChange, id: UUID, categoryWindow: UUID?) {
        lock.lock()
        defer { lock.unlock() }
        edits.append(QueuedEdit(id: id, change: change, categoryWindow: categoryWindow))
        if case .skillMetadata(let slug, _, _) = change { renameHolds[slug]?.observe(change) }
    }

    func retargetSkill(from old: String, to new: String, ids: Set<UUID>) {
        lock.lock()
        defer { lock.unlock() }
        for index in edits.indices where ids.contains(edits[index].id) {
            edits[index].change = edits[index].change.retargetingSkill(from: old, to: new)
        }
    }

    func finish(_ id: UUID) {
        lock.lock()
        defer { lock.unlock() }
        edits.removeAll { $0.id == id }
    }

    /// Transfer a failed queue item without a gap in its projection. Updates retain FIFO order.
    func retainRefused(_ projection: RefusedManifestProjection, id: UUID) {
        lock.lock()
        defer { lock.unlock() }
        edits.removeAll { $0.id == id }
        if projection.fields.isEmpty {
            refused.removeAll { $0.id == id }
        } else if let index = refused.firstIndex(where: { $0.id == id }) {
            refused[index].projection = projection
        } else {
            refused.append((id, projection))
        }
    }

    func forgetRefused(_ id: UUID) {
        lock.lock()
        defer { lock.unlock() }
        refused.removeAll { $0.id == id }
    }

    /// Plain edits cross contexts; SwiftData objects remain on their owning executor.
    func projectingEdits(onto snapshot: ManifestSnapshot, keepingLocalCreates: Bool = false,
                         readLocal: () -> ManifestSnapshot? = { nil })
        -> (snapshot: ManifestSnapshot, retainedWindows: Set<UUID>) {
        lock.lock()
        let changes = edits
        let retainedEdits = refused
        let holds = Array(renameHolds.values)
        lock.unlock()
        let hasRefusedRename = changes.contains { $0.change.refusedRename(in: snapshot) != nil }
        let needsLocal = !holds.isEmpty || hasRefusedRename || retainedEdits.contains { $0.projection.intentMove != nil }
        let local = needsLocal ? readLocal() : nil
        let creates = retainedEdits.flatMap { $0.projection.createdSkills } + changes.compactMap { edit -> SkillOverlay? in
            if case .createSkill(let skill) = edit.change { return skill }
            return nil
        }
        var projected = snapshot
        projectRenameHolds(holds, onto: &projected, durable: snapshot, local: local)
        for edit in retainedEdits {
            edit.projection.project(onto: &projected, keepingLocalCreates: keepingLocalCreates,
                                    knownCreates: creates, local: local, durable: snapshot)
        }
        var retained: Set<UUID> = []
        for edit in changes {
            let change = edit.change
            if let rename = change.refusedRename(in: snapshot) {
                var own = rename.details.original
                if let current = local?.skills.first(where: { $0.slug == rename.new }),
                   ManifestService.sameCreation(current, own) { own = current }
                own.slug = rename.new
                projected.skills.removeAll { $0.slug.lowercased() == rename.new.lowercased() }
                projected.skills.append(own)
                continue
            }
            if keepingLocalCreates, case .createSkill = change {
                RefusedManifestProjection(fields: [.change(change)], cachedLocal: nil)
                    .project(onto: &projected, keepingLocalCreates: true, knownCreates: creates)
                continue
            }
            do { try change.validate(in: projected) } catch { continue }
            let before = projected.categories
            change.apply(to: &projected)
            if let window = edit.categoryWindow, before != projected.categories { retained.insert(window) }
        }
        return (projected, retained)
    }

    /// A local rename/delete removes its row, but does not own the peer overlay under that slug.
    func preservePeer(_ slug: String) {
        lock.lock()
        defer { lock.unlock() }
        preservedPeers.insert(slug)
    }

    func preservedPeerNames() -> Set<String> {
        lock.lock()
        defer { lock.unlock() }
        return preservedPeers
    }

    /// Whole-row writers share this boundary. A collision's last observed durable overlay belongs to
    /// the peer even while the window's row contains this Mac's typed values. Startup's rewrite also
    /// keeps disk's value for every field a registered retirement or deletion still owes.
    static func snapshotForPublication(using manifest: ManifestSnapshotting, context: ModelContext,
                                       root: String, guardingPendingRenames: Bool = false,
                                       preservingOwedDeletions: Bool = false) throws -> ManifestSnapshot {
        var snapshot = try manifest.snapshot(from: context)
        let local = snapshot
        let guards = shared(for: context.container).publicationGuards(guardingPendingRenames: guardingPendingRenames)
        let creates = guards.queuedCreates + guards.projections.flatMap(\.createdSkills)
        let owesDeletions = preservingOwedDeletions && guards.projections.contains(where: hasOwedDeletionFields)
        let needsDisk = !guards.preserved.isEmpty || !creates.isEmpty || !guards.renames.isEmpty
            || !guards.holds.isEmpty || owesDeletions
        let disk = needsDisk ? try manifest.read(fromRoot: root) : nil
        let known = creates + (disk?.skills ?? [])
        for projection in guards.projections {
            projection.intentMove?.apply(to: &snapshot, durable: disk ?? local, local: local, knownCreates: known)
        }
        for peer in disk?.skills ?? [] {
            let collision = creates.contains { $0.slug == peer.slug && !ManifestService.sameCreation($0, peer) }
            guard guards.preserved.contains(peer.slug) || collision else { continue }
            snapshot.skills.removeAll { $0.slug == peer.slug }
            snapshot.skills.append(peer)
        }
        if let disk {
            preserveRenameHolds(guards.holds, from: disk, local: local, in: &snapshot)
            for change in guards.renames {
                guard let rename = change.refusedRename(in: disk) else { continue }
                keepRenameRecords(from: disk, old: rename.old, new: rename.new, in: &snapshot)
            }
            if owesDeletions { preserveOwedDeletions(guards.projections, from: disk, in: &snapshot) }
        }
        return snapshot
    }

    /// The moved row and its pending assignments cannot take either durable name before refusal.
    static func keepRenameRecords(from disk: ManifestSnapshot, old: String, new: String,
                                  in snapshot: inout ManifestSnapshot) {
        let names = Set([old.lowercased(), new.lowercased()])
        func affected(_ slug: String) -> Bool { names.contains(slug.lowercased()) }
        snapshot.skills.removeAll { affected($0.slug) }
        snapshot.skills += disk.skills.filter { affected($0.slug) }
        snapshot.deployIntents.removeAll { affected($0.skillSlug) }
        snapshot.deployIntents += disk.deployIntents.filter { affected($0.skillSlug) }
        for index in snapshot.categories.indices {
            snapshot.categories[index].skillSlugs.removeAll(where: affected)
        }
        for category in disk.categories {
            let members = category.skillSlugs.filter(affected)
            guard !members.isEmpty else { continue }
            if let index = snapshot.categories.firstIndex(where: { $0.name == category.name }) {
                snapshot.categories[index].skillSlugs += members
            } else {
                snapshot.categories.append(CategoryRecord(name: category.name,
                    projectKeys: category.projectKeys, skillSlugs: members))
            }
        }
    }

    func invalidate() {
        lock.lock()
        defer { lock.unlock() }
        pending = true
        ingestedHead = nil
    }

    func record(_ result: RebuildResult, head: String?) {
        lock.lock()
        defer { lock.unlock() }
        pending = result.storeUnreadable || result.ingestIncomplete
        ingestedHead = pending ? nil : head
    }

    struct Observation<Value> {
        let value: Value
        let before: String?
        let after: String?
        var stable: Bool { before == after }
    }

    /// Own both samples, including callers that prepare values for a different executor.
    static func observe<Value>(head: () -> String?, rebuild: () throws -> Value) rethrows -> Observation<Value> {
        let before = head()
        let value = try rebuild()
        return Observation(value: value, before: before, after: head())
    }

    func accept<Value>(_ observation: Observation<Value>, result: RebuildResult) {
        if observation.stable { record(result, head: observation.after) } else { invalidate() }
    }

    /// Writers call this under sync.lock, before applying their local edit. Rebuilding after
    /// the edit could replace it with the still-pending disk snapshot.
    static func rebuildIfNeeded(using service: StoreRebuildServiceProtocol, root: String,
                                context: ModelContext, files: FileServiceProtocol = FileService()) throws {
        guard shared(for: context.container).requiresRebuild(at: GitHeadStamp(fileService: files).state(root: root)) else {
            return
        }
        _ = try rebuild(using: service, root: root, context: context, files: files)
    }

    /// All sync writers use the same failure admission, including protocol-based rebuild services.
    static func rebuild(using service: StoreRebuildServiceProtocol, root: String,
                        context: ModelContext, files: FileServiceProtocol = FileService(),
                        headStamp: (() -> String?)? = nil) throws -> RebuildResult {
        let readHead = headStamp ?? { GitHeadStamp(fileService: files).read(root: root) }
        let observation = observe(head: readHead) { service.rebuild(fromRoot: root, context: context) }
        let result = observation.value
        shared(for: context.container).accept(observation, result: result)
        guard observation.stable else { throw SyncError.ingestIncomplete }
        if result.manifestDamaged { throw ManifestError.damaged }
        if result.storeUnreadable { throw SyncError.storeUnreadable(result.warnings) }
        if result.ingestIncomplete { throw StoreIngestFailure(result) }
        return result
    }
}

extension StoreIngestState {
    private struct PublicationGuards {
        let projections: [RefusedManifestProjection]; let renames: [ManifestChange]
        let queuedCreates: [SkillOverlay]; let holds: [RenameHold]; let preserved: Set<String>
    }

    private func publicationGuards(guardingPendingRenames: Bool) -> PublicationGuards {
        lock.lock()
        defer { lock.unlock() }
        let renames = guardingPendingRenames ? edits.map(\.change).filter {
            if case .renameSkill = $0 { return true }; return false
        } : []
        let queuedCreates = edits.compactMap { edit -> SkillOverlay? in
            if case .createSkill(let overlay) = edit.change { return overlay }; return nil
        }
        return PublicationGuards(projections: refused.map(\.projection), renames: renames,
            queuedCreates: queuedCreates, holds: Array(renameHolds.values), preserved: preservedPeers)
    }

    /// Writers reserve the rollback name and refuse deployment edits to the moved row until settlement.
    var pendingSkillRenames: [(old: String, new: String)] {
        lock.lock()
        defer { lock.unlock() }
        return edits.compactMap {
            guard case .renameSkill(let old, let new, _) = $0.change else { return nil }
            return (old, new)
        }
    }

    private static func hasOwedDeletionFields(_ projection: RefusedManifestProjection) -> Bool {
        projection.fields.contains {
            switch $0 {
            case .intent, .change(.categorySkill(_, _, false)), .change(.retireSkill),
                 .change(.retireLocalSkill), .change(.deleteSkill): return true
            default: return false
            }
        }
    }

    private static func preserveOwedDeletions(_ projections: [RefusedManifestProjection],
                                              from disk: ManifestSnapshot, in snapshot: inout ManifestSnapshot) {
        for projection in projections {
            for field in projection.fields {
                switch field {
                case .change(.categorySkill(let name, let slug, false)):
                    preserveOwedMembership(name: name, slug: slug, in: projection, from: disk, into: &snapshot)
                case .intent(let intent): preserveOwedIntents(matching: { $0 == intent }, from: disk, into: &snapshot)
                case .change(.retireSkill(let slug)): preserveOwedRetire(slug: slug, from: disk, into: &snapshot)
                case .change(.retireLocalSkill(let slug, let machine)):
                    preserveOwedIntents(matching: { $0.skillSlug == slug && $0.machineID == machine },
                                        from: disk, into: &snapshot)
                case .change(.deleteSkill(let slug)):
                    if let diskSkill = disk.skills.first(where: { $0.slug == slug }) {
                        snapshot.skills.removeAll { $0.slug == slug }; snapshot.skills.append(diskSkill)
                    }
                default: break
                }
            }
        }
    }

    private static func preserveOwedMembership(name: String, slug: String, in projection: RefusedManifestProjection,
                                               from disk: ManifestSnapshot, into snapshot: inout ManifestSnapshot) {
        let resolved = projection.resolveCategory(for: name, in: disk)
        guard !resolved.isUndecided, let target = resolved.name,
              let diskCategory = disk.categories.first(where: { $0.name == target }) else { return }
        if diskCategory.skillSlugs.contains(slug) { ensureMembership(slug, in: diskCategory, of: &snapshot) } else {
            ManifestChange.categorySkill(target, slug, false).apply(to: &snapshot)
        }
    }

    private static func preserveOwedRetire(slug: String, from disk: ManifestSnapshot, into snapshot: inout ManifestSnapshot) {
        for index in snapshot.categories.indices { snapshot.categories[index].skillSlugs.removeAll { $0 == slug } }
        for category in disk.categories where category.skillSlugs.contains(slug) {
            ensureMembership(slug, in: category, of: &snapshot)
        }
        preserveOwedIntents(matching: { $0.skillSlug == slug }, from: disk, into: &snapshot)
    }

    private static func preserveOwedIntents(matching match: (DeployIntentRecord) -> Bool,
                                            from disk: ManifestSnapshot, into snapshot: inout ManifestSnapshot) {
        snapshot.deployIntents.removeAll(where: match)
        snapshot.deployIntents += disk.deployIntents.filter { match($0) && !snapshot.deployIntents.contains($0) }
    }

    private static func ensureMembership(_ slug: String, in diskCategory: CategoryRecord,
                                         of snapshot: inout ManifestSnapshot) {
        if let index = snapshot.categories.firstIndex(where: { $0.name == diskCategory.name }) {
            if !snapshot.categories[index].skillSlugs.contains(slug) { snapshot.categories[index].skillSlugs.append(slug) }
        } else {
            snapshot.categories.append(CategoryRecord(name: diskCategory.name,
                projectKeys: diskCategory.projectKeys, skillSlugs: [slug]))
        }
    }
}

/// Carries the rebuild's actual cause through every writer, including non-sync operations.
struct StoreIngestFailure: LocalizedError {
    let cause: String
    init(_ result: RebuildResult) {
        let details = result.ingestFailureDetails.isEmpty ? result.warnings : result.ingestFailureDetails
        if !details.isEmpty {
            cause = details.joined(separator: "\n")
        } else if result.categoryReadFailed {
            cause = "Couldn't read this Mac's categories."
        } else if result.skillReadFailed {
            cause = "Couldn't read this Mac's skills."
        } else if result.deployIntentReadFailed {
            cause = "Couldn't read this Mac's deployment requests."
        } else if result.skillListFailed {
            cause = "Couldn't list the skills directory."
        } else {
            cause = "Couldn't save this Mac's library."
        }
    }
    var errorDescription: String? { "Rebuilding the local store failed: " + cause }
}
