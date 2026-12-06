import Foundation
import SwiftData

extension CLILibraryHandler {
    private func deletionFailed(_ notice: SkillLibraryViewModel.DeletionNotice?) -> Bool {
        if case .failed = notice { return true }
        if case .pending = notice { return true }
        return false
    }

    func delete(_ slug: String, options: CLILibraryOptions) async throws -> CLIReply {
        let skill = try resolver.skill(slug)
        try requireSavedDraft(skill)
        let library = runtime.library, platform = runtime.platformVM
        guard !library.libraryUnavailable else {
            return .failure("store_unreadable", library.persistentFenceReason ?? "The library is unavailable.",
                hint: "Relaunch Pensieve and try again.", exit: 1)
        }
        let projects = try context.fetch(FetchDescriptor<Project>())
        let preview = platform.removeAllDeploys(skill: skill, projects: projects, dryRun: true) {
            try platform.localSkillProjectDeployEvidence(skill: skill, projects: projects, context: context, readOnly: true)
        }
        var fields = try deletionValue(skill, preview: preview)
        let data = CLIValue.object(fields)
        if preview.batch.hasFailures {
            var envelope = CLIReply.failure("deletion_refused", preview.batch.readFailures.map(\.message).joined(separator: " "),
                hint: "Resolve the deployment record problem in Pensieve and retry.", exit: 1).envelope
            envelope.data = data
            return CLIReply(envelope: envelope, exitCode: 1)
        }
        if let reply = try previewOrConfirmation(data, options: options) { return reply }
        var changed = false
        let skillID = skill.id
        let presentation = SkillLibraryViewModel.DeletionPresentation(
            presentsInWindow: false, syncLockPath: library.manifestSaves?.lockPath ?? runtime.syncLockPath)
        let completed = SkillDeletionFlow.delete(skill: skill, library: library, platformVM: platform,
            projects: projects, context: context, reportChanges: { changed = $0 }, presentation: presentation)
        if let reply = try earlyDeletionRefusal(slug: slug, library: library,
            presentation: presentation, preview: preview, plan: data) {
            return reply
        }
        if completed { runtime.upstreamHistory.remove(skillID: skillID) }
        await library.manifestSaves?.waitUntilIdle()
        let waiting = library.manifestSaves?.deletionWaitsForRepair(slug) == true
        let message = [presentation.notice?.message, waiting ? ManifestSaveModel.waitingForRepairMessage : nil]
            .compactMap { $0 }.joined(separator: " ")
        if !completed || deletionFailed(presentation.notice) || waiting {
            var envelope = CLIReply.failure(changed ? "partial" : "deletion_refused",
                message.isEmpty ? "Deletion did not complete." : message,
                hint: waiting ? "Repair the library file in Pensieve."
                    : "Inspect the remaining skill and deployments in Pensieve before retrying.", exit: 1).envelope
            envelope.changed = changed
            envelope.data = try deletionFailureData(slug: slug, preview: preview, plan: data)
            return CLIReply(envelope: envelope, exitCode: 1)
        }
        fields["warnings"] = .array(presentation.notice.map { [.string($0.message)] } ?? [])
        return success(.object(fields), changed: true)
    }

    private func earlyDeletionRefusal(
        slug: String, library: SkillLibraryViewModel, presentation: SkillLibraryViewModel.DeletionPresentation,
        preview: SkillCleanupResult, plan: CLIValue
    ) throws -> CLIReply? {
        if presentation.refusedForPendingSave {
            return try pendingSaveDeletionRefusal(slug: slug, library: library,
                presentation: presentation, preview: preview, plan: plan)
        }
        if let lockRefusal = presentation.syncLockRefusal {
            return try syncLockDeletionRefusal(lockRefusal, slug: slug, preview: preview, plan: plan)
        }
        return nil
    }

    private func syncLockDeletionRefusal(
        _ refusal: SkillLibraryViewModel.DeletionSyncLockRefusal,
        slug: String, preview: SkillCleanupResult, plan: CLIValue
    ) throws -> CLIReply {
        var envelope: CLIEnvelope
        switch refusal {
        case .busy:
            envelope = CLIReply.failure("sync_running", "Sync is running. Try again when it finishes.",
                hint: "Wait for sync to finish, then retry.", exit: 1, retryable: true).envelope
        case .unavailable(let message):
            envelope = CLIReply.failure("deletion_refused", message,
                hint: "Check Pensieve's sync lock before retrying.", exit: 1, retryable: false).envelope
        }
        envelope.changed = false
        envelope.data = try deletionFailureData(slug: slug, preview: preview, plan: plan)
        return CLIReply(envelope: envelope, exitCode: 1)
    }

    private func pendingSaveDeletionRefusal(
        slug: String, library: SkillLibraryViewModel, presentation: SkillLibraryViewModel.DeletionPresentation,
        preview: SkillCleanupResult, plan: CLIValue
    ) throws -> CLIReply {
        let damaged = library.manifestSaves?.libraryDamaged == true
        var envelope = CLIReply.failure("deletion_refused",
            presentation.notice?.message ?? "Deletion did not complete.",
            hint: damaged ? "Repair the library file in Pensieve, then run this command again."
                : "Wait a moment, then run this command again.",
            exit: 1, retryable: !damaged).envelope
        envelope.changed = false
        envelope.data = try deletionFailureData(slug: slug, preview: preview, plan: plan)
        return CLIReply(envelope: envelope, exitCode: 1)
    }

    private func deletionFailureData(slug: String, preview: SkillCleanupResult, plan: CLIValue) throws -> CLIValue {
        let remaining = try context.fetch(FetchDescriptor<Skill>()).first { $0.directoryName == slug }
        let remainingPaths = preview.plannedRemovals.filter { files.fileExists(at: $0.artifactPath)
            || files.isSymlink(at: $0.artifactPath) }.map(\.artifactPath)
        return .object(["plan": plan, "skillRetained": .bool(remaining != nil),
            "remainingDeployments": .array(remainingPaths.map(CLIValue.string))])
    }
    private func deletionValue(_ skill: Skill, preview: SkillCleanupResult) throws -> [String: CLIValue] {
        let slug = skill.directoryName
        let intents = try context.fetch(FetchDescriptor<MachineDeployIntent>(
            predicate: #Predicate { $0.skillSlug == slug })).map(\.key).sorted()
        let categories = try context.fetch(FetchDescriptor<Category>())
            .filter { $0.skillSlugs.contains(slug) }.map { $0.id.uuidString }.sorted()
        return ["slug": .string(slug), "id": .string(skill.id.uuidString),
            "installedCommit": skill.installedOrigin.map { .string($0.installedCommit) } ?? .null,
            "intents": .array(intents.map(CLIValue.string)), "categories": .array(categories.map(CLIValue.string)),
            "deployments": .array(preview.plannedRemovals.sorted { $0.artifactPath < $1.artifactPath }.map {
            .object(["agent": .string($0.platform.cliID), "path": .string($0.artifactPath),
                "project": $0.projectPath.map(CLIValue.string) ?? .null])
        })]
    }

}
