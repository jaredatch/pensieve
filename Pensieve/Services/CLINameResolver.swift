import Foundation
import SwiftData

struct CLICommandRefusal: Error {
    let reply: CLIReply
}

@MainActor
struct CLINameResolver {
    let context: ModelContext
    let files: FileServiceProtocol

    static func projectPath(_ argument: String, cwd: String) throws -> String {
        let supplied = ProjectRegistration.submissionPath(argument)
        guard !supplied.isEmpty else {
            throw CLICommandRefusal(reply: .failure("usage", "A project needs a folder.",
                hint: "Pass a project folder path.", exit: 64))
        }
        return PathSyntax.isAbsolute(supplied) ? supplied : URL(fileURLWithPath: supplied,
            relativeTo: URL(fileURLWithPath: cwd)).path
    }

    func skill(_ slug: String) throws -> Skill {
        let skills = try context.fetch(FetchDescriptor<Skill>())
        guard let skill = skills.first(where: { $0.directoryName == slug }) else {
            throw missing("skill", slug, choices: skills.map(\.directoryName), hint: "Run pensieve skill list.")
        }
        return skill
    }

    func agent(_ name: String) throws -> PlatformTarget {
        let aliases: [String: PlatformTarget] = ["claude-code": .claudeCode, "grok-cli": .grok,
            "xai": .grok, "hermes-agent": .hermes, "agy": .antigravity]
        if let agent = aliases[name.lowercased()] ?? PlatformTarget.allCases.first(where: { $0.cliID == name.lowercased() }) {
            return agent
        }
        throw missing("agent", name, choices: PlatformTarget.allCases.map(\.cliID), hint: "Run pensieve agent list.")
    }

    func project(_ name: String, cwd: String) async throws -> Project {
        let pathLike = name == "." || PathSyntax.hasSeparator(name)
        let lookupPath = try pathLike ? Self.projectPath(name, cwd: cwd)
            : URL(fileURLWithPath: name, relativeTo: URL(fileURLWithPath: cwd)).path
        let projects = try context.fetch(FetchDescriptor<Project>())
        let snapshots = projects.map { (id: $0.id, name: $0.name, path: $0.path) }
        let files = files
        let (path, ids) = await BlockingWork.run {
            let path = files.realPath(at: lookupPath)
            let ids = snapshots.filter {
                (!pathLike && $0.name.caseInsensitiveCompare(name) == .orderedSame) || files.realPath(at: $0.path) == path
            }.map { $0.id }
            return (path, Set(ids))
        }
        let matches = try context.fetch(FetchDescriptor<Project>()).filter { ids.contains($0.id) }
        guard matches.allSatisfy({ project in
            snapshots.contains { $0.id == project.id && $0.name == project.name && $0.path == project.path }
        }) else {
            throw CLICommandRefusal(reply: .failure("project_changed", "The project changed during lookup.",
                hint: "Run the command again with its current name or path.", exit: 3, retryable: true))
        }
        guard matches.count <= 1 else {
            throw ambiguous("project", name, candidates: matches.map {
                $0.name + " — " + $0.path + " (" + $0.id.uuidString + ")"
            })
        }
        guard let project = matches.first else {
            if pathLike {
                throw CLICommandRefusal(reply: .failure("project_not_registered", "No registered project at \(path).",
                    hint: "Run pensieve project add \(name).", exit: 4))
            }
            throw missing("project", name, choices: projects.map(\.name),
                hint: "Run pensieve project list or pensieve project add <path>.")
        }
        return project
    }

    func machine(_ name: String, catalog: DeployTargetCatalog) throws -> DeployIntentMachine {
        let machines = catalog.machines
        let aliases = catalog.publishedNamesByID
        let byID = machines.filter { $0.id.caseInsensitiveCompare(name) == .orderedSame }
        let byName = machines.filter { $0.name.caseInsensitiveCompare(name) == .orderedSame }
        let byAlias = machines.filter {
            aliases[$0.id]?.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) == true }
        let matches = !byID.isEmpty ? byID : (!byName.isEmpty ? byName : byAlias)
        guard matches.count <= 1 else {
            throw ambiguous("machine", name, candidates: matches.map { $0.name + " — " + $0.id })
        }
        guard let match = matches.first else {
            throw missing("machine", name, choices: machines.map(\.name), hint: "Run pensieve machine list.")
        }
        return match
    }

    private func ambiguous(_ kind: String, _ name: String, candidates: [String]) -> CLICommandRefusal {
        var reply = CLIReply.failure("ambiguous",
            "More than one \(kind) matches \(name): " + candidates.sorted().joined(separator: "; "),
            hint: "Use a project path or a machine ID from pensieve \(kind) list.", exit: 5)
        var envelope = reply.envelope
        envelope.data = .object(["candidates": .array(candidates.sorted().map(CLIValue.string))])
        reply = CLIReply(envelope: envelope, exitCode: reply.exitCode)
        return CLICommandRefusal(reply: reply)
    }

    private func missing(_ kind: String, _ name: String, choices: [String], hint: String) -> CLICommandRefusal {
        let query = name.lowercased()
        let closest = Self.closestNames(to: query, in: choices)
        let advice = closest.isEmpty ? hint : "Closest names: " + closest.joined(separator: ", ") + ". " + hint
        return CLICommandRefusal(reply: .failure(kind + "_not_found", "No \(kind) named \(name).", hint: advice, exit: 4))
    }

    /// The three nearest choices by edit distance. A name much longer than every choice gets none: the
    /// distance is at least the length gap, and ranking every choice against a very long name (tens of
    /// thousands of characters) takes seconds on the main thread.
    static func closestNames(to query: String, in choices: [String]) -> [String] {
        let longest = choices.map(\.count).max() ?? 0
        guard query.count <= max(32, 2 * longest) else { return [] }
        let scored: [(name: String, distance: Int)] = choices.map { ($0, distance(query, $0.lowercased())) }
        return scored.sorted {
            $0.distance == $1.distance ? $0.name < $1.name : $0.distance < $1.distance
        }.prefix(3).map { $0.name }
    }

    private static func distance(_ left: String, _ right: String) -> Int {
        let right = Array(right)
        var previous = Array(0...right.count)
        for (index, letter) in left.enumerated() {
            var row = [index + 1]
            for (column, other) in right.enumerated() {
                row.append(min(row[column] + 1, previous[column + 1] + 1, previous[column] + (letter == other ? 0 : 1)))
            }
            previous = row
        }
        return previous.last ?? 0
    }
}
