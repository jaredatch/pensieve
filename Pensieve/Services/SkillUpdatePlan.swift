import Foundation
import SwiftData

struct UpdateCheckout {
    let directory: String
    let sessionDirectory: String
}

struct SkillUpdatePlan {
    let slug: String
    let origin: InstalledOrigin
    let drifted: Bool
    let update: PinnedSkillUpdate?
}

extension UpdateCheckService {
    /// Check the same remote heads and trees as Check Now without persisting check flags or cursors.
    func planUpdates(slugs: Set<String>, context: ModelContext,
                     verify: ([SkillUpdatePlan], [UUID: String]) throws -> Void) throws -> [SkillUpdatePlan] {
        var checkouts: [UUID: UpdateCheckout] = [:]
        defer {
            for session in Set(checkouts.values.map(\.sessionDirectory)) {
                try? fileService.deleteDirectory(at: session)
            }
        }
        let skills = try context.fetch(FetchDescriptor<Skill>()).filter { slugs.contains($0.directoryName) }
        let batches = try planBatches(for: skills)
        var plans: [SkillUpdatePlan] = []
        for key in batches.keys.sorted(by: batchOrder) {
            let snapshots = batches[key] ?? []
            let credential = credentialStore.credential(forHost: CredentialHost.githubInstall)
            guard UpstreamHistoryService.isSafeRef(key.ref) else {
                throw UpdateCheckError.trackedRefNotFound(key.ref)
            }
            guard let head = try gitService.remoteHead(remote: key.cloneRemote, ref: key.ref, credential: credential) else {
                throw UpdateCheckError.trackedRefNotFound(key.ref)
            }
            let diagnostics = UpdateBatchDiagnostics(probe: { try gitService.probeUsability() })
            let (date, trees) = try readMovedHead(key: key, head: head, snapshots: snapshots,
                credential: credential, diagnostics: diagnostics,
                checkoutPaths: snapshots.map(\.origin.path), retainingCheckout: { checkout in
                    for snapshot in snapshots { checkouts[snapshot.id] = checkout }
                })
            for (snapshot, treeResult) in trees {
                let tree = try treeResult.get()
                guard let skill = skills.first(where: { $0.id == snapshot.id }) else {
                    throw SkillUpdateFlowError.skillNotFound
                }
                plans.append(try makeUpdatePlan(skill: skill, snapshot: snapshot, head: head, tree: tree, date: date))
            }
        }
        let sorted = plans.sorted { $0.slug < $1.slug }
        try verify(sorted, checkouts.mapValues(\.directory))
        return sorted
    }

    private func planBatches(for skills: [Skill]) throws -> [BatchKey: [Snapshot]] {
        var batches: [BatchKey: [Snapshot]] = [:]
        for skill in skills {
            guard let origin = skill.installedOrigin, skill.hasLinkedOrigin else {
                throw SkillUpdateFlowError.missingPinnedUpdate
            }
            guard InstallRelativePathPolicy.isValid(origin.path) else {
                throw SkillInstallError.invalidRepositoryPath(origin.path)
            }
            guard let remote = validateRemote(origin.repo) else { throw UpdateCheckError.unsupportedRepositoryRemote }
            batches[BatchKey(repo: remote.repo, cloneRemote: remote.cloneRemote, ref: origin.ref), default: []]
                .append(makeSnapshot(skill: skill, origin: origin))
        }
        return batches
    }

    private func makeUpdatePlan(skill: Skill, snapshot: Snapshot, head: String,
                                tree: String, date: Date) throws -> SkillUpdatePlan {
        let drifted = try driftedLocally(skill: skill)
        // Detached metadata supplies the existing pinned-update constructor without changing the library.
        let proposed = Skill(name: skill.name, skillDescription: skill.skillDescription,
            directoryName: skill.directoryName)
        proposed.id = skill.id
        proposed.installedOrigin = snapshot.origin
        proposed.upstreamCommit = head
        proposed.upstreamTree = tree
        proposed.upstreamCommitDate = date
        return SkillUpdatePlan(slug: skill.directoryName, origin: snapshot.origin, drifted: drifted,
            update: tree == snapshot.origin.installedTree ? nil : try PinnedSkillUpdate(skill: proposed))
    }
}

extension SkillInstallService {
    func applyAndReport(_ update: PinnedSkillUpdate, expectedOrigin: InstalledOrigin,
                        allowLocalOverwrite: Bool, registration: SyncBodyWriteRegistration,
                        context: ModelContext) throws -> SkillUpdateCompletion {
        guard let skill = try context.fetch(FetchDescriptor<Skill>()).first(where: { $0.id == update.skillID }) else {
            throw SkillUpdateFlowError.skillNotFound
        }
        guard skill.installedOrigin == expectedOrigin else { throw SkillUpdateFlowError.repositoryChanged }
        try applyUpdate(update, allowLocalOverwrite: allowLocalOverwrite,
            bodyWriteRegistration: registration, context: context)
        guard let data = skill.installedOriginData else {
            throw SyncedStateMutationError(underlyingError: SkillUpdateFlowError.skillNotFound)
        }
        return SkillUpdateCompletion(skillID: skill.id, name: skill.name, skillDescription: skill.skillDescription,
            installedOriginData: data, updatedAt: skill.updatedAt)
    }
}
