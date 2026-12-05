import Foundation

enum PinnedCommitFetchError: Error {
    case invalidCommit
    case unavailable
}

extension GitService {
    /// Fetch the tip's complete commit graph, without checking out files or fetching the saved pin.
    /// A successful fetch can still be empty when the server itself has only shallow history.
    @_disfavoredOverload
    func pinnedCommitIsReachable(_ commit: String, from tip: String, remote: String,
                                 into path: String, credential: GitCredential?) throws -> Bool? {
        guard Self.isHistoryObjectID(commit), Self.isHistoryObjectID(tip) else {
            throw PinnedCommitFetchError.invalidCommit
        }
        try runOrThrow(["init", "--bare", "--quiet", "--", path], in: nil, environment: Self.historyEnvironment)
        let args = ["-C", path, "fetch", "--quiet", "--no-tags", "--update-shallow", "--filter=tree:0",
                    "--recurse-submodules=no",
                    "--", remote, tip]
        let output = try runUpstreamHistoryNetwork(args, credential: credential)
        guard output.exit == 0 else {
            throw commandError(output, args: args, authenticationRemote: remote)
        }
        // Accept the server's shallow roots so a cut graph stays visibly shallow locally.
        guard try objectExists(tip + "^{commit}", at: path),
              try !isShallowRepository(at: path) else { return nil }
        // Missing in this complete graph means withdrawn; asking merge-base would throw for it.
        guard try objectExists(commit + "^{commit}", at: path) else { return false }
        return try isAncestor(commit, of: tip, at: path)
    }

    /// Fetch only the saved commit and check out only the skill's folder (plus parent attributes for line endings).
    @_disfavoredOverload
    func downloadPinnedCommit(remote: String, commit: String, path: String, into destination: String,
                              credential: GitCredential?) throws {
        guard Self.isHistoryObjectID(commit) else { throw PinnedCommitFetchError.invalidCommit }
        guard InstallRelativePathPolicy.isValid(path) else {
            throw SkillInstallError.invalidRepositoryPath(path)
        }
        try runOrThrow(["init", "--quiet", "--", destination], in: nil, environment: Self.historyEnvironment)
        let args = [
            "-C", destination, "fetch", "--quiet", "--no-tags", "--filter=blob:none", "--depth", "1",
            "--recurse-submodules=no", "--", remote, commit
        ]
        let output = try run(args, in: nil, credential: credential, environment: Self.historyEnvironment)
        if output.exit != 0 {
            // Only git's rejection of this exact object earns the missing-commit message.
            // Do not infer absence from authentication, transport, or arbitrary remote text.
            let missingObjectLines = [
                "fatal: remote error: upload-pack: not our ref \(commit)",
                "fatal: git upload-pack: not our ref \(commit)",
                "fatal: couldn't find remote ref \(commit)"
            ]
            if output.stderr.split(whereSeparator: \.isNewline).contains(where: { missingObjectLines.contains(String($0)) }) {
                throw PinnedCommitFetchError.unavailable
            }
            throw commandError(output, args: args, authenticationRemote: remote)
        }
        let fetchedCommit = try resolvedFetchHeadCommit(at: destination)
        try fetchMissingObjectsAndCheckout(
            commit: fetchedCommit,
            paths: [path],
            remote: remote,
            repositoryPath: destination,
            credential: credential
        )
    }

    /// Fetch a tracked branch or tag blobless, then optionally fetch and check out only the requested folders.
    /// Empty `paths` fetches no file contents and checks out nothing; `[""]` covers the entire repository.
    @_disfavoredOverload
    func downloadTrackedRef(remote: String, ref: String, paths: [String], into destination: String,
                            credential: GitCredential?) throws {
        guard UpstreamHistoryService.isSafeRef(ref) else {
            throw UpdateCheckError.trackedRefNotFound(ref)
        }
        if let invalid = paths.first(where: { !InstallRelativePathPolicy.isValid($0) }) {
            throw SkillInstallError.invalidRepositoryPath(invalid)
        }
        try runOrThrow(["init", "--quiet", "--", destination], in: nil, environment: Self.historyEnvironment)
        try fetchTrackedRefTip(remote: remote, ref: ref, repositoryPath: destination, credential: credential)
        let fetchedCommit = try resolvedFetchHeadCommit(at: destination)
        try fetchMissingObjectsAndCheckout(
            commit: fetchedCommit,
            paths: paths,
            remote: remote,
            repositoryPath: destination,
            credential: credential
        )
    }

    private func fetchTrackedRefTip(remote: String, ref: String, repositoryPath: String,
                                    credential: GitCredential?) throws {
        let branchArgs = [
            "-C", repositoryPath, "fetch", "--quiet", "--no-tags", "--filter=blob:none", "--depth", "1",
            "--recurse-submodules=no", "--", remote, "refs/heads/\(ref)"
        ]
        let branchFetch = try run(branchArgs, in: nil, credential: credential, environment: Self.historyEnvironment)
        if branchFetch.exit == 0 { return }
        let branchFailure = commandError(branchFetch, args: branchArgs, authenticationRemote: remote)
        if case .authenticationFailed = branchFailure { throw branchFailure }
        guard isMissingRemoteRef(branchFetch) else { throw branchFailure }

        let tagArgs = [
            "-C", repositoryPath, "fetch", "--quiet", "--no-tags", "--filter=blob:none", "--depth", "1",
            "--recurse-submodules=no", "--", remote, "refs/tags/\(ref)"
        ]
        let tagFetch = try run(tagArgs, in: nil, credential: credential, environment: Self.historyEnvironment)
        if tagFetch.exit == 0 { return }
        let tagFailure = commandError(tagFetch, args: tagArgs, authenticationRemote: remote)
        if case .authenticationFailed = tagFailure { throw tagFailure }
        if isMissingRemoteRef(tagFetch) {
            throw UpdateCheckError.trackedRefNotFound(ref)
        }
        throw tagFailure
    }

    private func resolvedFetchHeadCommit(at repositoryPath: String) throws -> String {
        let args = ["-C", repositoryPath, "rev-parse", "--verify", "FETCH_HEAD^{commit}"]
        let output = try runOrThrow(args, in: nil, environment: Self.historyEnvironment)
        let value = output.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else {
            throw commandError(args: args, exitCode: output.exit,
                               detail: "git returned an empty commit", confirmingProbe: output.confirmingProbe)
        }
        return value
    }

    private func fetchMissingObjectsAndCheckout(
        commit: String,
        paths: [String],
        remote: String,
        repositoryPath: String,
        credential: GitCredential?
    ) throws {
        try runOrThrow(
            ["-C", repositoryPath, "update-ref", "--no-deref", "HEAD", commit],
            in: nil, environment: Self.historyEnvironment
        )
        guard !paths.isEmpty else { return }

        let wholeRepository = paths.contains(where: \.isEmpty)
        let fetchSpecs = wholeRepository ? ["."] : scopedFetchPathspecs(for: paths)
        try prefetchMissingObjects(
            commit: commit,
            pathspecs: fetchSpecs,
            remote: remote,
            repositoryPath: repositoryPath,
            credential: credential
        )
        if wholeRepository {
            try runOrThrow(
                ["-C", repositoryPath, "checkout", "--quiet", "--detach", commit],
                in: nil, environment: Self.historyEnvironment
            )
            return
        }
        try checkoutScopedPaths(paths, commit: commit, repositoryPath: repositoryPath)
    }

    private func prefetchMissingObjects(
        commit: String,
        pathspecs: [String],
        remote: String,
        repositoryPath: String,
        credential: GitCredential?
    ) throws {
        let revListArgs = [
            "-C", repositoryPath, "rev-list", "--objects", "--missing=print", "--no-object-names",
            commit, "--"
        ] + pathspecs
        let output = try runOrThrow(revListArgs, in: nil, environment: Self.historyEnvironment)
        var seen: Set<String> = []
        var missing: [String] = []
        for line in output.stdout.split(whereSeparator: \Character.isNewline) {
            guard line.first == "?" else { continue }
            let object = String(line.dropFirst())
            guard Self.isHistoryObjectID(object) else {
                throw commandError(args: ["rev-list"], exitCode: 0, detail: "git returned malformed missing object ID")
            }
            if seen.insert(object).inserted {
                missing.append(object)
            }
        }
        guard !missing.isEmpty else { return }

        let input = try historyInput(missing, repositoryPath: repositoryPath)
        defer { try? fileService.deleteFile(at: input) }
        let fetchArgs = [
            "-C", repositoryPath, "-c", "fetch.negotiationAlgorithm=noop", "fetch", "--quiet", "--no-tags",
            "--no-write-fetch-head", "--recurse-submodules=no", "--filter=blob:none", "--stdin", "--", remote
        ]
        let fetched = try run(fetchArgs, in: nil, credential: credential, inputPath: input,
                              environment: Self.historyEnvironment)
        guard fetched.exit == 0 else {
            throw commandError(fetched, args: fetchArgs, authenticationRemote: remote)
        }
    }

    private func checkoutScopedPaths(_ paths: [String], commit: String, repositoryPath: String) throws {
        let skillSpecs = Self.deduplicated(paths.map(Self.literalPathspec))
        let listArgs = ["-C", repositoryPath, "ls-tree", "-r", "-z", "--name-only", commit, "--"] + skillSpecs
        let listed = try runData(listArgs, in: nil, environment: Self.historyEnvironment)
        guard listed.exit == 0 else {
            throw dataCommandError(listed, args: listArgs)
        }
        if !listed.stdout.isEmpty {
            try runOrThrow(["-C", repositoryPath, "read-tree", commit], in: nil, environment: Self.historyEnvironment)
            let input = repositoryPath + "/.git/pensieve-checkout-" + UUID().uuidString
            try fileService.writeData(at: input, data: listed.stdout)
            defer { try? fileService.deleteFile(at: input) }
            try runOrThrow(
                ["-C", repositoryPath, "checkout-index", "-f", "--stdin", "-z"],
                in: nil, inputPath: input, environment: Self.historyEnvironment
            )
        }
        try materializeExistingParentDirectories(for: paths, commit: commit, repositoryPath: repositoryPath)
    }

    private func materializeExistingParentDirectories(for paths: [String], commit: String,
                                                      repositoryPath: String) throws {
        for path in paths {
            let components = PathSyntax.components(path)
            guard components.count > 1 else { continue }
            var prefix = ""
            for component in components.dropLast() {
                prefix = prefix.isEmpty ? component : prefix + "/" + component
                let full = repositoryPath + "/" + prefix
                if fileService.directoryExists(at: full) || fileService.isSymlink(at: full) { continue }
                let check = try run(
                    ["-C", repositoryPath, "cat-file", "-t", "\(commit):\(prefix)"],
                    in: nil, environment: Self.historyEnvironment
                )
                guard check.exit == 0,
                      check.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "tree" else {
                    break
                }
                try fileService.createDirectory(at: full)
            }
        }
    }

    private func scopedFetchPathspecs(for paths: [String]) -> [String] {
        var specs: [String] = []
        for path in paths {
            specs.append(Self.literalPathspec(".gitattributes"))
            let components = PathSyntax.components(path)
            if components.count > 1 {
                var prefix = ""
                for component in components.dropLast() {
                    prefix = prefix.isEmpty ? component : prefix + "/" + component
                    specs.append(Self.literalPathspec(prefix + "/.gitattributes"))
                }
            }
            specs.append(Self.literalPathspec(path))
        }
        return Self.deduplicated(specs)
    }

    private static func deduplicated(_ values: [String]) -> [String] {
        var seen: Set<String> = []
        return values.filter { seen.insert($0).inserted }
    }
}
