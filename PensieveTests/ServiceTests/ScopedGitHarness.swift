import Foundation
import SwiftData
import XCTest
@testable import Pensieve

/// Real-git wrapper helpers shared by pinned-download and update-check scope tests.
struct ScopedGitHarness {
    let root: String
    let traceDir: String
    let wrapperPath: String
    let files = FileService()

    var commandsFile: String { traceDir + "/commands" }
    var argvFile: String { traceDir + "/argv" }
    var credentialsFile: String { traceDir + "/credentials" }
    var objectsFile: String { traceDir + "/objects" }
    var filesFile: String { traceDir + "/files" }
    var checkedOutCopy: String { traceDir + "/checked-out" }

    init(root: String, name: String = "harness",
         expectedCredentialToken: String? = nil,
         onLsRemoteAdvanceRepo: (repo: String, script: String)? = nil) throws {
        self.root = root
        self.traceDir = root + "/trace-" + name
        self.wrapperPath = root + "/git-wrapper-" + name
        try files.createDirectory(at: traceDir)
        let snapshotScript = traceDir + "/snapshot.py"
        try files.writeFile(at: snapshotScript, content: Self.snapshotPythonScript)
        let credentialBlock = expectedCredentialToken.map { Self.credentialShellBlock(token: $0, file: credentialsFile) } ?? ""
        let moveBlock = onLsRemoteAdvanceRepo.map { Self.moveShellBlock(traceDir: traceDir, script: $0.script) } ?? ""
        let script = """
        #!/bin/sh
        repo_dir=""
        cmd=""
        printf '%s\\n' "$*" >> '\(argvFile)'
        skip_next=0
        capture_dir=0
        for arg in "$@"; do
          if [ "$capture_dir" -eq 1 ]; then repo_dir="$arg"; capture_dir=0; continue; fi
          if [ "$skip_next" -eq 1 ]; then skip_next=0; continue; fi
          case "$arg" in
            -C) capture_dir=1 ;;
            -c) skip_next=1 ;;
            -*) ;;
            *) cmd="$arg"; break ;;
          esac
        done
        printf '%s\\n' "$cmd" >> '\(commandsFile)'
        \(credentialBlock)
        if [ "$cmd" = "rev-parse" ] && [ -n "$repo_dir" ]; then
          last=""
          for a in "$@"; do last="$a"; done
          if [ "$last" = "HEAD" ]; then
            GIT_NO_LAZY_FETCH=1 /usr/bin/git -C "$repo_dir" cat-file --batch-all-objects \
              --batch-check='%(objecttype) %(objectname)' > '\(objectsFile)' 2>/dev/null || true
            /usr/bin/python3 '\(snapshotScript)' "$repo_dir" '\(filesFile)' '\(checkedOutCopy)'
          fi
        fi
        \(moveBlock)
        exec /usr/bin/git "$@"
        """
        try files.writeExecutableFile(at: wrapperPath, content: script)
    }

    private static func credentialShellBlock(token: String, file: String) -> String {
        """
        marker=missing
        if [ "$PENSIEVE_GIT_PASSWORD" = '\(token)' ] && [ "$PENSIEVE_GIT_USERNAME" = "installer" ] \
        && [ "$PENSIEVE_GIT_HOST" = "github.com" ] && [ -x "$GIT_ASKPASS" ]; then
          marker=received
        fi
        printf '%s\\t%s\\t%s\\n' "$marker" "$cmd" "$*" >> '\(file)'
        """
    }

    private static func moveShellBlock(traceDir: String, script: String) -> String {
        """
        if [ "$cmd" = "ls-remote" ] && mkdir '\(traceDir)/moved-once' 2>/dev/null; then
          /usr/bin/git "$@"
          status=$?
          if [ "$status" -eq 0 ]; then
            \(script)
          fi
          exit "$status"
        fi
        """
    }

    private static let snapshotPythonScript = """
    import os, shutil, sys
    repo, out_files, copy_dir = sys.argv[1], sys.argv[2], sys.argv[3]
    entries = []
    for dirpath, dirnames, filenames in os.walk(repo):
        if ".git" in dirnames:
            dirnames.remove(".git")
        for name in sorted(filenames):
            entries.append(os.path.relpath(os.path.join(dirpath, name), repo))
        for name in list(dirnames):
            full = os.path.join(dirpath, name)
            if os.path.islink(full):
                entries.append(os.path.relpath(full, repo))
                dirnames.remove(name)
    entries.sort()
    with open(out_files, "w") as f:
        for e in entries:
            f.write(e + "\\n")
    if os.path.exists(copy_dir):
        shutil.rmtree(copy_dir)
    os.makedirs(copy_dir, exist_ok=True)
    for e in entries:
        src = os.path.join(repo, e)
        dst = os.path.join(copy_dir, e)
        os.makedirs(os.path.dirname(dst), exist_ok=True)
        if os.path.islink(src):
            os.symlink(os.readlink(src), dst)
        else:
            shutil.copy2(src, dst)
    """

    func gitService(askpassHelperPath: String) -> GitService {
        GitService(fileService: files, askpassHelperPath: askpassHelperPath, executablePath: wrapperPath)
    }

    func commands() throws -> [String] {
        guard files.fileExists(at: commandsFile) else { return [] }
        return try files.readFile(at: commandsFile)
            .split(whereSeparator: \.isNewline).map(String.init)
    }

    func fetchCount() throws -> Int {
        try commands().filter { $0 == "fetch" }.count
    }

    func cloneCount() throws -> Int {
        try commands().filter { $0 == "clone" }.count
    }

    func downloadedBlobs() throws -> Set<String> {
        guard files.fileExists(at: objectsFile) else { return [] }
        var blobs: Set<String> = []
        for line in try files.readFile(at: objectsFile).split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: " ", maxSplits: 1)
            if parts.count == 2, parts[0] == "blob" {
                blobs.insert(String(parts[1]))
            }
        }
        return blobs
    }

    func checkedOutFiles() throws -> Set<String> {
        guard files.fileExists(at: filesFile) else { return [] }
        return Set(try files.readFile(at: filesFile)
            .split(whereSeparator: \.isNewline).map(String.init))
    }

    func credentialReceipts(for command: String) throws -> [String] {
        guard files.fileExists(at: credentialsFile) else { return [] }
        return try files.readFile(at: credentialsFile)
            .split(whereSeparator: \.isNewline)
            .compactMap { line -> String? in
                let parts = line.split(separator: "\t", maxSplits: 2)
                guard parts.count >= 2, parts[1] == Substring(command) else { return nil }
                return String(parts[0])
            }
    }

    func allArgv() throws -> String {
        guard files.fileExists(at: argvFile) else { return "" }
        return try files.readFile(at: argvFile)
    }

    @discardableResult
    static func rawGit(_ args: [String], env additions: [String: String] = [:]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = args
        var env = ProcessInfo.processInfo.environment
        env["GIT_TERMINAL_PROMPT"] = "0"
        env["GIT_AUTHOR_NAME"] = "Test"
        env["GIT_AUTHOR_EMAIL"] = "test@pensieve.local"
        env["GIT_COMMITTER_NAME"] = "Test"
        env["GIT_COMMITTER_EMAIL"] = "test@pensieve.local"
        additions.forEach { env[$0] = $1 }
        process.environment = env
        let out = Pipe()
        let err = Pipe()
        process.standardOutput = out
        process.standardError = err
        try process.run()
        let outData = out.fileHandleForReading.readDataToEndOfFile()
        let errData = err.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        if process.terminationStatus != 0 {
            let detail = String(bytes: errData, encoding: .utf8) ?? ""
            throw GitError.commandFailed(args: args, exitCode: process.terminationStatus, stderr: detail)
        }
        return String(bytes: outData, encoding: .utf8) ?? ""
    }

    static func blobOID(in repository: String, revision: String, path: String) throws -> String {
        try rawGit(["-C", repository, "rev-parse", "\(revision):\(path)"])
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func snapshotDirectory(_ directory: String, files: FileService = FileService()) throws -> [String: (Data, Bool)] {
        var result: [String: (Data, Bool)] = [:]
        func walk(_ current: String, prefix: String) throws {
            for name in try files.listDirectory(at: current).sorted() {
                if prefix.isEmpty && name == ".git" { continue }
                let full = current + "/" + name
                let relative = prefix.isEmpty ? name : prefix + "/" + name
                if files.directoryExists(at: full) && !files.isSymlink(at: full) {
                    try walk(full, prefix: relative)
                } else {
                    result[relative] = (try files.readData(at: full), files.isUserExecutableFile(at: full))
                }
            }
        }
        if files.directoryExists(at: directory) {
            try walk(directory, prefix: "")
        }
        return result
    }
}
