import Foundation

extension SkillInstallService {
    func cloneForInstall(remote: String, branch: String?, into path: String,
                         credential _: GitCredential?) throws {
        let installCredential = credentialStore.credential(forHost: CredentialHost.githubInstall)
        do {
            try gitService.cloneShallow(
                remote: remote,
                branch: branch,
                into: path,
                credential: installCredential
            )
        } catch {
            throw Self.mappedRepositoryError(error)
        }
    }

    func downloadPinnedUpdate(remote: String, commit: String, path: String, into destination: String) throws {
        let credential = credentialStore.credential(forHost: CredentialHost.githubInstall)
        do {
            try gitService.downloadPinnedCommit(remote: remote, commit: commit, path: path,
                                                into: destination, credential: credential)
        } catch PinnedCommitFetchError.unavailable {
            throw SkillUpdateFlowError.pinnedCommitUnavailable(String(commit.prefix(7)))
        } catch {
            throw Self.mappedRepositoryError(error)
        }
    }

    static func mappedRepositoryError(_ error: Error) -> Error {
        guard let gitError = error as? GitError else { return error }
        switch gitError {
        case .unusable, .repositoryUnreadable, .outputReadFailed:
            return error
        case .authenticationFailed:
            return SkillInstallError.authenticationFailed
        case let .commandFailed(_, _, stderr, _):
            let detail = stderr.lowercased()
            if Self.isAuthenticationFailure(detail) {
                return SkillInstallError.authenticationFailed
            }
            if gitError.isRepositoryNotFound {
                return SkillInstallError.repositoryNotFound
            }
            if gitError.isNetworkFailure { return SkillInstallError.networkUnavailable }
            return error
        }
    }

    private static func isAuthenticationFailure(_ detail: String) -> Bool {
        let markers = [
            "authentication failed",
            "could not read username",
            "invalid username or password",
            "permission denied (publickey)",
            "http 401",
            "http 403",
            "error: 401",
            "error: 403"
        ]
        return markers.contains { detail.contains($0) }
    }
}
