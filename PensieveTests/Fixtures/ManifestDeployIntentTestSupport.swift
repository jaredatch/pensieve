import Foundation
@testable import Pensieve

/// Helpers scoped to `ManifestDeployIntentTests`:
/// - local-only git config writes in a scrubbed environment (`--file`)
/// - `GIT_TRACE` wrapper construction and maintenance-launch detection
enum ManifestDeployIntentTestSupport {
    static let scrubbedGitEnvironment: [String: String] = [
        "PATH": "/usr/bin:/bin",
        "GIT_CONFIG_NOSYSTEM": "1",
        "GIT_CONFIG_GLOBAL": "/dev/null"
    ]

    struct CommandError: Error, LocalizedError, CustomStringConvertible {
        let executable: String
        let arguments: [String]
        let exitCode: Int32
        let output: String

        var description: String {
            "\(executable) \(arguments.joined(separator: " ")) failed with exit \(exitCode): \(output)"
        }

        var errorDescription: String? { description }
    }

    struct ConfigMissingError: Error, LocalizedError, CustomStringConvertible {
        let path: String

        var description: String { "Expected git config file does not exist: \(path)" }
        var errorDescription: String? { description }
    }

    static func runScrubbedGit(_ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = arguments
        process.environment = scrubbedGitEnvironment
        let outputPipe = Pipe()
        process.standardOutput = outputPipe
        process.standardError = outputPipe
        try process.run()
        let outputData = outputPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let text = decodeLossyUTF8(outputData).trimmingCharacters(in: .whitespacesAndNewlines)
            throw CommandError(
                executable: "/usr/bin/git",
                arguments: arguments,
                exitCode: process.terminationStatus,
                output: text
            )
        }
    }

    static func setGitConfig(inConfigFile configPath: String, key: String, value: String) throws {
        guard FileManager.default.fileExists(atPath: configPath) else {
            throw ConfigMissingError(path: configPath)
        }
        try runScrubbedGit(["config", "--file", configPath, key, value])
    }

    static func disableAutoMaintenance(inRepository path: String, bare: Bool = false) throws {
        let configPath = bare ? path + "/config" : path + "/.git/config"
        try setGitConfig(inConfigFile: configPath, key: "maintenance.auto", value: "false")
        try setGitConfig(inConfigFile: configPath, key: "gc.auto", value: "0")
    }

    static func makeTracingGit(
        wrapperPath: String,
        tracePath: String,
        askpassHelperPath: String = TestPaths.gitAskpassHelperPath,
        ignoreHostConfig: Bool = false
    ) throws -> GitService {
        var lines = [
            "#!/bin/sh",
            "export GIT_TRACE=\(shellSingleQuoted(tracePath))"
        ]
        if ignoreHostConfig {
            lines.append("export GIT_CONFIG_NOSYSTEM=1")
            lines.append("export GIT_CONFIG_GLOBAL=/dev/null")
        }
        lines.append("exec /usr/bin/git \"$@\"")
        let script = lines.joined(separator: "\n") + "\n"
        try script.write(toFile: wrapperPath, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: wrapperPath)
        return GitService(askpassHelperPath: askpassHelperPath, executablePath: wrapperPath)
    }

    static func readTrace(at path: String) throws -> String {
        decodeLossyUTF8(try Data(contentsOf: URL(fileURLWithPath: path)))
    }

    static func maintenanceLaunches(in traceContent: String) -> [String] {
        traceContent
            .split(whereSeparator: \.isNewline)
            .map(String.init)
            .filter { line in
                line.contains("run_command:")
                    && (line.contains("maintenance run") || line.contains("gc --auto"))
            }
    }

    static func maintenanceLaunches(inTraceAt path: String) throws -> [String] {
        guard FileManager.default.fileExists(atPath: path) else { return [] }
        return maintenanceLaunches(in: try readTrace(at: path))
    }

    static func traceContainsCommand(_ words: [String], in traceContent: String) -> Bool {
        for rawLine in traceContent.split(whereSeparator: \.isNewline) {
            let line = String(rawLine)
            guard line.contains("trace: built-in:") || line.contains("trace: run_command:") else {
                continue
            }
            if lineContainsWordsInOrder(line, words: words) {
                return true
            }
        }
        return false
    }

    static func decodeLossyUTF8(_ data: Data) -> String {
        String(bytes: data, encoding: .utf8) ?? String(bytes: data, encoding: .isoLatin1) ?? ""
    }

    private static func shellSingleQuoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func lineContainsWordsInOrder(_ line: String, words: [String]) -> Bool {
        var searchStart = line.startIndex
        for word in words {
            guard let range = line.range(of: word, range: searchStart..<line.endIndex) else {
                return false
            }
            searchStart = range.upperBound
        }
        return true
    }
}
