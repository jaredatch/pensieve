import Darwin
import Foundation

/// Gathers refusal diagnostics when removing a `ManifestDeployIntentTests` temporary folder fails:
/// original error chain, remaining entries deepest-first (capped at 20 with total), entry-by-entry
/// removal refusals of their own, whether the second pass cleared the folder, and live git processes.
enum ManifestDeployIntentTeardownDiagnostics {
    struct TeardownRemovalError: Error, LocalizedError, CustomStringConvertible {
        let report: String

        var description: String { report }
        var errorDescription: String? { report }
    }

    struct GitProcessEntry: Equatable {
        let pid: String
        let ppid: String
        let elapsed: String
        let command: String
    }

    private struct RefusedEntry {
        let path: String
        let kind: String
        let posixCode: Int32
        let posixMessage: String
    }

    static func removeDirectoryWithDiagnostics(at root: String) throws {
        do {
            try FileManager.default.removeItem(atPath: root)
        } catch {
            throw buildRemovalDiagnosticError(root: root, originalError: error)
        }
    }

    static func runningGitProcesses() -> Result<[GitProcessEntry], Error> {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/ps")
        process.arguments = ["-axww", "-o", "pid=,ppid=,etime=,command="]
        let stdoutPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            let data = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else {
                return .failure(ManifestDeployIntentTestSupport.CommandError(
                    executable: "/bin/ps",
                    arguments: process.arguments ?? [],
                    exitCode: process.terminationStatus,
                    output: ""
                ))
            }
            let output = ManifestDeployIntentTestSupport.decodeLossyUTF8(data)
            return .success(parseGitProcesses(from: output))
        } catch {
            return .failure(error)
        }
    }

    static func parseGitProcesses(from psOutput: String) -> [GitProcessEntry] {
        psOutput.split(whereSeparator: \.isNewline).compactMap { rawLine in
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, let parsed = splitPSLine(line) else { return nil }
            return commandNamesGit(parsed.command) ? parsed : nil
        }
    }

    private static func normalizedRoot(_ path: String) -> String {
        var result = path
        while result.count > 1 && result.hasSuffix("/") {
            result.removeLast()
        }
        return result
    }

    private static func buildRemovalDiagnosticError(root: String, originalError: Error) -> TeardownRemovalError {
        let base = normalizedRoot(root)
        let remaining = remainingEntriesDeepestFirst(under: base)
        let secondPass = runEntryByEntrySecondPass(root: base, entries: remaining)
        let gitProcesses = runningGitProcesses()

        var lines: [String] = []
        lines.append("Failed to remove temporary directory: \(base)")
        lines.append("Original error: \(formatErrorChain(originalError))")

        let shownEntries = Array(remaining.prefix(20))
        lines.append(
            "Remaining entries after refusal (total: \(remaining.count), showing \(shownEntries.count), deepest first):"
        )
        if shownEntries.isEmpty {
            lines.append("  (none)")
        } else {
            for entry in shownEntries {
                lines.append("  - \(entry)")
            }
            if remaining.count > shownEntries.count {
                lines.append("  ... and \(remaining.count - shownEntries.count) more")
            }
        }

        lines.append("Entry-by-entry removal refusals:")
        if secondPass.refused.isEmpty {
            lines.append("  (none)")
        } else {
            for entry in secondPass.refused {
                lines.append("  - \(entry.path) [\(entry.kind)] POSIX \(entry.posixCode) (\(entry.posixMessage))")
            }
        }
        if secondPass.clearedFolder {
            lines.append("Second pass cleared the folder.")
        }

        lines.append("Running git processes:")
        switch gitProcesses {
        case let .success(entries) where entries.isEmpty:
            lines.append("  (none)")
        case let .success(entries):
            for entry in entries {
                lines.append("  - pid=\(entry.pid) ppid=\(entry.ppid) etime=\(entry.elapsed) cmd=\(entry.command)")
            }
        case let .failure(error):
            lines.append("  (failed to list processes: \(error))")
        }

        return TeardownRemovalError(report: lines.joined(separator: "\n"))
    }

    private static func formatErrorChain(_ error: Error) -> String {
        var parts: [String] = []
        var current: NSError? = error as NSError
        var depth = 0
        while let nsError = current, depth < 8 {
            var entry = "\(nsError.domain) code=\(nsError.code)"
            if nsError.domain == NSPOSIXErrorDomain {
                let posixMessage = String(cString: strerror(Int32(nsError.code)))
                entry += " (POSIX \(nsError.code): \(posixMessage))"
            }
            entry += " \"\(nsError.localizedDescription)\""
            parts.append(entry)
            current = nsError.userInfo[NSUnderlyingErrorKey] as? NSError
            depth += 1
        }
        return parts.joined(separator: " -> underlying: ")
    }

    private static func remainingEntriesDeepestFirst(under base: String) -> [String] {
        guard let enumerator = FileManager.default.enumerator(atPath: base) else {
            return []
        }
        var relativePaths: [String] = []
        while let relative = enumerator.nextObject() as? String {
            relativePaths.append(relative)
        }
        relativePaths.sort { lhs, rhs in
            let lhsDepth = lhs.split(separator: "/").count
            let rhsDepth = rhs.split(separator: "/").count
            if lhsDepth != rhsDepth { return lhsDepth > rhsDepth }
            return lhs < rhs
        }
        return relativePaths.map { base + "/" + $0 }
    }

    private static func entryKind(at path: String) -> (kind: String, isDirectory: Bool)? {
        var info = stat()
        guard lstat(path, &info) == 0 else {
            return nil
        }
        switch info.st_mode & S_IFMT {
        case S_IFREG: return ("file", false)
        case S_IFDIR: return ("folder", true)
        case S_IFLNK: return ("link", false)
        case S_IFIFO: return ("fifo", false)
        case S_IFSOCK: return ("socket", false)
        case S_IFCHR: return ("char-device", false)
        case S_IFBLK: return ("block-device", false)
        default: return ("other", false)
        }
    }

    private static func runEntryByEntrySecondPass(
        root base: String,
        entries: [String]
    ) -> (refused: [RefusedEntry], clearedFolder: Bool) {
        var refused: [RefusedEntry] = []
        var dirsWithFailedChild: Set<String> = []

        func recordAncestorsOfFailure(_ path: String) {
            var current = (path as NSString).deletingLastPathComponent
            while current.count >= base.count {
                dirsWithFailedChild.insert(current)
                if current == base { break }
                let parent = (current as NSString).deletingLastPathComponent
                if parent == current { break }
                current = parent
            }
        }

        func tryRemove(_ path: String) {
            guard let (kind, isDirectory) = entryKind(at: path) else {
                let statErrno = errno
                if statErrno == ENOENT { return }
                refused.append(RefusedEntry(
                    path: path,
                    kind: "unknown",
                    posixCode: statErrno,
                    posixMessage: String(cString: strerror(statErrno))
                ))
                recordAncestorsOfFailure(path)
                return
            }

            let rc = isDirectory ? rmdir(path) : unlink(path)
            if rc == 0 { return }

            let removeErrno = errno
            if removeErrno == ENOENT { return }
            if isDirectory,
               removeErrno == ENOTEMPTY || removeErrno == EEXIST,
               dirsWithFailedChild.contains(path) {
                return
            }

            let currentKind = entryKind(at: path)?.kind ?? kind
            refused.append(RefusedEntry(
                path: path,
                kind: currentKind,
                posixCode: removeErrno,
                posixMessage: String(cString: strerror(removeErrno))
            ))
            recordAncestorsOfFailure(path)
        }

        for entry in entries {
            tryRemove(entry)
        }
        tryRemove(base)

        var rootStat = stat()
        let clearedFolder = lstat(base, &rootStat) != 0 && errno == ENOENT
        return (refused, clearedFolder)
    }

    private static func splitPSLine(_ line: String) -> GitProcessEntry? {
        var index = line.startIndex
        func nextField() -> String? {
            while index < line.endIndex, line[index].isWhitespace {
                index = line.index(after: index)
            }
            guard index < line.endIndex else { return nil }
            let start = index
            while index < line.endIndex, !line[index].isWhitespace {
                index = line.index(after: index)
            }
            return String(line[start..<index])
        }

        guard let pid = nextField(), let ppid = nextField(), let elapsed = nextField() else {
            return nil
        }
        while index < line.endIndex, line[index].isWhitespace {
            index = line.index(after: index)
        }
        guard index < line.endIndex else { return nil }
        return GitProcessEntry(pid: pid, ppid: ppid, elapsed: elapsed, command: String(line[index...]))
    }

    private static func commandNamesGit(_ command: String) -> Bool {
        let tokens = command.split(whereSeparator: \.isWhitespace)
        for (index, token) in tokens.prefix(5).enumerated() {
            if index > 0 && token.hasPrefix("-") {
                break
            }
            let base = (String(token) as NSString).lastPathComponent.lowercased()
            if base == "git" || base.hasPrefix("git-") {
                return true
            }
        }
        return false
    }
}
