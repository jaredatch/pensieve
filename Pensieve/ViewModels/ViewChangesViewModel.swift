import Foundation
import Observation
import SwiftData

/// Preview lifetime belongs to the auxiliary window, independently of the Updates sheet.
@MainActor
@Observable
final class ViewChangesViewModel {
    enum State: Equatable {
        case idle
        case loading
        case loaded(PinnedSkillDiff)
        case failed(String)
        case stale(String)
    }

    private(set) var state: State = .idle
    // Equal previews can finish between render passes; a load still resets the window's sidebar default.
    private(set) var previewLoadID = UUID()
    private(set) var historyComparison: HistoryDiffComparison?
    private(set) var row: UpdatesRow?
    private(set) var selectedFileID: Int?
    private(set) var isRechecking = false
    private(set) var lineNotes: [[[Int: [String]]]] = []
    private(set) var requestedSkillID: UUID?

    private let library: SkillLibraryViewModel
    private let operations: UpdateReviewOperations
    private weak var updates: UpdatesViewModel?
    private var recheckFailureIdentity: ViewChangesIdentity?
    private(set) var offersRecheck = false
    private let skillLookup: (UUID, ModelContext) throws -> Skill?
    private var identity: ViewChangesIdentity?
    private var sessionID = UUID()
    @ObservationIgnored private var previewTask: Task<Void, Never>?

    init(library: SkillLibraryViewModel, operations: UpdateReviewOperations, updates: UpdatesViewModel? = nil,
         skillLookup: @escaping (UUID, ModelContext) throws -> Skill? = UpdatesViewModel.findSkill) {
        self.library = library
        self.operations = operations
        self.updates = updates
        self.skillLookup = skillLookup
        updates?.viewChanges = self
    }

    /// The window owns admission for its active same-skill Re-check.
    func isBusy(affecting skillID: UUID) -> Bool {
        isRechecking && requestedSkillID == skillID
    }

    var canRecheck: Bool {
        guard offersRecheck, let requestedSkillID, !isRechecking else { return false }
        return updates?.isBusy(affecting: requestedSkillID) != true
    }

    var files: [PinnedSkillFileDiff] {
        guard case let .loaded(preview) = state else { return [] }
        return preview.files
    }

    var selectedFile: PinnedSkillFileDiff? {
        guard let selectedFileID, files.indices.contains(selectedFileID) else { return nil }
        return files[selectedFileID]
    }

    var canUpdate: Bool {
        guard case .loaded = state else { return false }
        return row != nil && !isRechecking
    }

    var selectedFileNotes: [[Int: [String]]] {
        guard let selectedFileID, lineNotes.indices.contains(selectedFileID) else { return [] }
        return lineNotes[selectedFileID]
    }

    func selectFile(id: Int) {
        guard files.indices.contains(id) else { return }
        selectedFileID = id
    }

    func open(skillID: UUID, context: ModelContext, folderRevision: UInt64? = nil,
              folderRevisions: [String: UInt64] = [:]) {
        do {
            if historyComparison == nil, requestedSkillID == skillID, case .loaded = state,
               let skill = try skillLookup(skillID, context),
               identity == ViewChangesIdentity(skill: skill,
                   folderRevision: folderRevision ?? folderRevisions[skill.directoryName, default: 0]) {
                return
            }
            close()
            requestedSkillID = skillID
            guard let skill = try skillLookup(skillID, context) else {
                markStale("This skill was deleted.", allowsRecheck: false)
                return
            }
            identity = ViewChangesIdentity(skill: skill,
                                           folderRevision: folderRevision ?? folderRevisions[skill.directoryName, default: 0])
            guard UpdatesViewModel.isEligibleForUpdates(skill) else {
                markStale("This skill no longer has an update.", allowsRecheck: skill.hasLinkedOrigin)
                return
            }
            row = try UpdatesViewModel.makeRow(skill: skill, driftedLocally: false)
            state = .loading
            let session = sessionID
            previewTask = Task { await loadPreview(context: context, session: session) }
        } catch {
            state = .failed(UpdatesViewModel.readable(error))
            offersRecheck = UpdatesViewModel.offersRecheck(error)
        }
    }

    func openHistory(_ comparison: HistoryDiffComparison, context: ModelContext) {
        if historyComparison == comparison, case .loaded = state { validateHistory(context: context); return }
        close()
        requestedSkillID = comparison.skillID
        historyComparison = comparison
        do {
            guard let skill = try skillLookup(comparison.skillID, context) else {
                markStale("This skill was deleted.", allowsRecheck: false)
                return
            }
            identity = ViewChangesIdentity(skill: skill,
                folderRevision: library.folderChangeRevisions[skill.directoryName, default: 0])
            guard validateHistory(context: context) else { return }
            state = .loading
            let session = sessionID
            previewTask = Task { await loadPreview(context: context, session: session) }
        } catch { state = .failed(UpdatesViewModel.readable(error)) }
    }

    @discardableResult
    private func validateHistory(context: ModelContext) -> Bool {
        guard let comparison = historyComparison else { return true }
        if case .stale = state { return false }
        do {
            guard let skill = try skillLookup(comparison.skillID, context), !skill.isDeleted else {
                markStale("This skill was deleted.", allowsRecheck: false)
                return false
            }
            let revision = UpstreamHistoryLocalRevision(appWriteRevision: library.appWriteRevision,
                                                        watcherEventSequence: library.watcherEventSequence)
            if comparison.revision != revision || identity?.updatedAt != skill.updatedAt
                || identity?.folderRevision != library.folderChangeRevisions[skill.directoryName, default: 0] {
                markStale("This comparison may be out of date. Open it again from History to compare the current copy.",
                          allowsRecheck: false)
                return false
            }
            return true
        } catch {
            markStale("Couldn't verify whether this comparison is current. Open it again from History.", allowsRecheck: false)
            return false
        }
    }

    func retry(context: ModelContext, folderRevision: UInt64? = nil, folderRevisions: [String: UInt64] = [:]) {
        guard let requestedSkillID, !isRechecking else { return }
        open(skillID: requestedSkillID, context: context, folderRevision: folderRevision, folderRevisions: folderRevisions)
    }

    func validate(skills: [Skill], folderRevisions: [String: UInt64], context: ModelContext) {
        if historyComparison != nil {
            validateHistory(context: context)
            return
        }
        guard let identity else { return }
        let skill: Skill?
        do {
            // A filtered Query can still contain the prior skill while SwiftUI switches its filter.
            skill = try skills.first(where: { $0.modelContext != nil && !$0.isDeleted && $0.id == identity.skillID })
                ?? skillLookup(identity.skillID, context)
        } catch {
            markStale("Couldn't verify whether this preview is current: " + UpdatesViewModel.readable(error),
                      allowsRecheck: true)
            return
        }
        let message: String?
        var allowsRecheck = false
        if let skill, skill.modelContext != nil, !skill.isDeleted {
            // A retired preview keeps its failure reason until reopened; deletion still takes precedence below.
            if case .stale = state { return }
            let current = ViewChangesIdentity(skill: skill, folderRevision: folderRevisions[skill.directoryName, default: 0])
            if current == recheckFailureIdentity { return }
            if let row, let origin = skill.installedOrigin,
               origin.installedCommit == row.upstreamCommit, origin.installedTree == row.upstreamTree {
                message = "This skill was updated."
                allowsRecheck = true
            } else if !UpdatesViewModel.isEligibleForUpdates(skill) {
                message = "This skill no longer has an update."
                allowsRecheck = skill.hasLinkedOrigin
            } else if current != identity {
                message = "This skill changed since you opened its preview. Open View Changes again to review the current update."
            } else { message = nil }
        } else { message = "This skill was deleted." }
        guard let message else { return }
        markStale(message, allowsRecheck: allowsRecheck)
    }

    private func markStale(_ message: String, allowsRecheck: Bool) {
        offersRecheck = allowsRecheck
        isRechecking = false
        retirePreview()
        state = .stale(message)
        selectedFileID = nil
    }

    func close() {
        retirePreview()
        identity = nil
        requestedSkillID = nil
        offersRecheck = false
        recheckFailureIdentity = nil
        isRechecking = false
        row = nil
        historyComparison = nil
        selectedFileID = nil
        state = .idle
    }

    private func retirePreview() {
        lineNotes = []
        sessionID = UUID()
        previewTask?.cancel()
        previewTask = nil
    }

    private func loadPreview(context: ModelContext, session: UUID) async {
        guard sessionID == session, !Task.isCancelled else { return }
        let requested = row, comparison = historyComparison
        let container = context.container
        let diff = operations.diffOperation
        do {
            let (preview, notes) = try await BlockingWork.run(priority: .userInitiated) {
                try GitCancellation.$isReadOnly.withValue(true) {
                    try Task.checkCancellation()
                    let preview: PinnedSkillDiff
                    if let comparison { preview = try comparison.build() } else if let requested {
                        preview = try diff(requested, container)
                    } else { throw SkillUpdateFlowError.skillNotFound }
                    let notes = preview.files.map { file in
                        file.diff?.hunks.map { ViewChangesPresentation.lineNotes($0.lines) } ?? []
                    }
                    try Task.checkCancellation()
                    return (preview, notes)
                }
            }
            guard sessionID == session, !Task.isCancelled else { return }
            guard validateHistory(context: context) else { return }
            lineNotes = notes
            selectedFileID = preview.files.indices.first
            state = .loaded(preview)
            previewLoadID = UUID()
        } catch {
            guard sessionID == session, !Task.isCancelled else { return }
            state = .failed(UpdatesViewModel.readable(error))
            offersRecheck = UpdatesViewModel.offersRecheck(error)
        }
        guard sessionID == session else { return }
        previewTask = nil
    }

}

extension ViewChangesViewModel {
    func recheck(context: ModelContext) {
        guard canRecheck, let requestedSkillID else { return }
        retirePreview()
        state = .loading
        isRechecking = true
        let session = sessionID
        let operation = operations.recheckOperation
        let container = context.container
        previewTask = Task {
            guard self.sessionID == session, !Task.isCancelled else { return }
            let result = await BlockingWork.run(priority: .userInitiated) {
                Result { try UpdatesViewModel.performUnlessCancelled { try operation(requestedSkillID, container) } }
            }
            guard self.sessionID == session, !Task.isCancelled else { return }
            let failure: String?
            switch result {
            case let .success(completion):
                UpdatesViewModel.applyRecheckCompletion(completion, context: context)
                failure = completion.checkError
            case let .failure(error): failure = UpdatesViewModel.readable(error)
            }
            if failure == nil {
                self.open(skillID: requestedSkillID, context: context, folderRevisions: self.library.folderChangeRevisions)
            } else {
                // The check's own metadata write must not replace its error with an ineligibility message.
                if let skill = try? self.skillLookup(requestedSkillID, context), skill.modelContext != nil {
                    self.recheckFailureIdentity = ViewChangesIdentity(
                        skill: skill, folderRevision: self.library.folderChangeRevisions[skill.directoryName, default: 0]
                    )
                }
                self.isRechecking = false
                self.state = .failed(failure ?? "The check failed.")
                self.offersRecheck = true
                self.previewTask = nil
            }
        }
    }

}

struct ViewChangesIdentity: Equatable {
    let skillID: UUID
    let originData: Data?
    let upstreamCommit: String?
    let upstreamTree: String?
    let updateAvailable: Bool
    let checkError: String?
    let updatedAt: Date
    let folderRevision: UInt64

    init(skill: Skill, folderRevision: UInt64) {
        skillID = skill.id
        originData = skill.installedOriginData
        upstreamCommit = skill.upstreamCommit
        upstreamTree = skill.upstreamTree
        updateAvailable = skill.updateAvailable
        checkError = skill.checkError
        updatedAt = skill.updatedAt
        self.folderRevision = folderRevision
    }
}
