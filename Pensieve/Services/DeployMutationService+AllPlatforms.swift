import Foundation
import SwiftData

extension DeployMutationService {
    func setAllPlatforms(
        _ enabled: Bool,
        skill: Skill,
        context: ModelContext
    ) throws -> BatchResult {
        try withSelectionLock(skills: [skill], context: context) {
            let machineID = try dependencies.identity.identifier()
            let slug = skill.directoryName
            try Self.validate(machineID: machineID, slug: slug, platformRaw: MachineDeployIntent.allPlatformsRaw)
            let persistence = try persistAndReconcile(localMachineID: machineID, context: context) {
                try mutateLocalAllPlatforms(enabled, machineID: machineID, skill: skill, context: context)
            }
            var reconciliation = persistence.reconciliation
            if !persistence.mutated {
                reconciliation.append(dependencies.reconcile(context))
            }
            return reconciliation
        }
    }

    func setRemoteAllPlatforms(
        _ enabled: Bool,
        machineID: String,
        skill: Skill,
        context: ModelContext
    ) throws {
        try withSelectionLock(skills: [skill], context: context) {
            let slug = skill.directoryName
            try Self.validate(machineID: machineID, slug: slug, platformRaw: MachineDeployIntent.allPlatformsRaw)
            let localID = try dependencies.identity.identifier()
            guard machineID != localID else { throw DeployIntentModelError.remoteTargetIsThisMac }
            let remoteState = dependencies.stateService
                .readAll(fromRoot: dependencies.root)
                .first { $0.machineID == machineID }
            var holdsToRecord: [RemoteDeployKey] = []
            try persistIntentOnly(
                localMachineID: localID,
                context: context,
                onCommitted: {
                    for key in holdsToRecord {
                        self.recordRemoteChange(selected: false, key: key)
                    }
                },
                mutation: {
                    let outcome = try mutateRemoteAllPlatforms(
                        enabled, machineID: machineID, skillSlug: slug, remoteState: remoteState, context: context
                    )
                    holdsToRecord = outcome.holdsToRecord
                    return outcome.mutated
                }
            )
        }
    }

    func isCoveredByAllPlatformsRule(
        skillSlug: String,
        platform: PlatformTarget,
        machineID: String,
        target: DeployTarget,
        rows: [MachineDeployIntent]
    ) -> Bool {
        guard target.project == nil else { return false }
        let key = MachineDeployIntent.makeAllPlatformsKey(machineID: machineID, skillSlug: skillSlug)
        guard rows.contains(where: { $0.key == key }) else { return false }
        return platformVM.installedPlatforms().contains(platform)
    }

    private func mutateLocalAllPlatforms(
        _ enabled: Bool,
        machineID: String,
        skill: Skill,
        context: ModelContext
    ) throws -> Bool {
        let slug = skill.directoryName
        let rows = try context.fetch(FetchDescriptor<MachineDeployIntent>())
        let ruleKey = MachineDeployIntent.makeAllPlatformsKey(machineID: machineID, skillSlug: slug)
        guard enabled else {
            guard let existing = rows.first(where: { $0.key == ruleKey }) else { return false }
            context.delete(existing)
            return true
        }
        var existingKeys = Set(rows.map(\.key))
        var mutated = false
        for platform in platformVM.installedPlatforms() {
            guard platformVM.isDeployed(skill: skill, platform: platform, target: .userWide) else { continue }
            let key = MachineDeployIntent.makeKey(
                machineID: machineID, skillSlug: slug, platformRaw: platform.rawValue, projectKey: nil
            )
            guard existingKeys.insert(key).inserted else { continue }
            context.insert(MachineDeployIntent(
                machineID: machineID, skillSlug: slug, platformRaw: platform.rawValue
            ))
            mutated = true
        }
        if existingKeys.insert(ruleKey).inserted {
            context.insert(MachineDeployIntent(
                machineID: machineID, skillSlug: slug, platformRaw: MachineDeployIntent.allPlatformsRaw
            ))
            mutated = true
        }
        return mutated
    }

    private func mutateRemoteAllPlatforms(
        _ enabled: Bool,
        machineID: String,
        skillSlug: String,
        remoteState: MachineState?,
        context: ModelContext
    ) throws -> (mutated: Bool, holdsToRecord: [RemoteDeployKey]) {
        let rows = try context.fetch(FetchDescriptor<MachineDeployIntent>())
        let ruleKey = MachineDeployIntent.makeAllPlatformsKey(machineID: machineID, skillSlug: skillSlug)
        var existingKeys = Set(rows.map(\.key))
        if enabled {
            var mutated = false
            let held = dependencies.remoteRetractions.held
            let shownAgents = Set((remoteState?.agents ?? []).compactMap(PlatformTarget.init(rawValue:)))
            let reported = Set((remoteState?.userDeploys ?? []).compactMap { deploy -> PlatformTarget? in
                guard deploy.slug == skillSlug else { return nil }
                return PlatformTarget(rawValue: deploy.platform)
            })
            for platform in PlatformTarget.allCases where shownAgents.contains(platform) && reported.contains(platform) {
                let heldKey = RemoteDeployKey(
                    machineID: machineID, skillSlug: skillSlug, platformRaw: platform.rawValue, projectKey: nil
                )
                guard !held.contains(heldKey) else { continue }
                let key = MachineDeployIntent.makeKey(
                    machineID: machineID, skillSlug: skillSlug, platformRaw: platform.rawValue, projectKey: nil
                )
                guard existingKeys.insert(key).inserted else { continue }
                context.insert(MachineDeployIntent(
                    machineID: machineID, skillSlug: skillSlug, platformRaw: platform.rawValue
                ))
                mutated = true
            }
            if existingKeys.insert(ruleKey).inserted {
                context.insert(MachineDeployIntent(
                    machineID: machineID, skillSlug: skillSlug, platformRaw: MachineDeployIntent.allPlatformsRaw
                ))
                mutated = true
            }
            return (mutated, [])
        }
        guard let existing = rows.first(where: { $0.key == ruleKey }) else { return (false, []) }
        context.delete(existing)
        let holds = (remoteState?.userDeploys ?? []).compactMap { deploy -> RemoteDeployKey? in
            guard deploy.slug == skillSlug,
                  let platform = PlatformTarget(rawValue: deploy.platform) else { return nil }
            let key = MachineDeployIntent.makeKey(
                machineID: machineID, skillSlug: skillSlug, platformRaw: platform.rawValue, projectKey: nil
            )
            guard !existingKeys.contains(key) else { return nil }
            return RemoteDeployKey(
                machineID: machineID, skillSlug: skillSlug, platformRaw: platform.rawValue, projectKey: nil
            )
        }
        return (true, holds)
    }
}
