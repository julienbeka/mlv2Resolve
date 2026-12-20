// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// The projects of Resolve's current library, read to link one made before (or whose link was removed).
public enum ResolveProjectList {
    public struct Project: Equatable, Hashable, Sendable {
        public let name: String
        public let database: String
        public let folder: [String]
        public init(name: String, database: String, folder: [String]) {
            self.name = name; self.database = database; self.folder = folder
        }
        /// `Folder / Subfolder / Name`, as Resolve's Project Manager shows it.
        public var path: String { (folder + [name]).joined(separator: " / ") }
    }

    public struct Listing: Equatable, Sendable {
        public let projects: [Project]
        /// The project open in Resolve, if any.
        public let current: String?
    }

    public enum Outcome: Equatable, Sendable {
        case listed(Listing)
        case unavailable
        case failed(String)
    }

    public static var script: String {
        let url = Bundle.module.url(forResource: "resolve-list", withExtension: "lua")!
        return (try? String(contentsOf: url, encoding: .utf8)) ?? ""
    }

    public static func parse(_ output: String) -> Outcome {
        var database: String?
        var items: [(name: String, folder: [String])] = []
        var current: String?
        var listed = false
        for raw in output.split(whereSeparator: \.isNewline) {
            let line = String(raw)
            if line == "NO_RESOLVE" { return .unavailable }
            if line.hasPrefix("ERROR ") { return .failed(String(line.dropFirst(6))) }
            if line == "LISTED" { listed = true; continue }
            let fields = line.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
            switch fields.first {
            case "DATABASE" where fields.count == 2:
                database = ResolveProjectStore.unhex(fields[1])
            case "CURRENT" where fields.count == 2:
                current = ResolveProjectStore.unhex(fields[1])
            case "ITEM" where fields.count == 3:
                guard let name = ResolveProjectStore.unhex(fields[1]), !name.isEmpty else { continue }
                let folder = fields[2] == "-" ? [] : fields[2].split(separator: ",").compactMap { ResolveProjectStore.unhex(String($0)) }
                items.append((name, folder))
            default: continue
            }
        }
        guard listed, let database, !database.isEmpty else {
            return .failed(String(output.suffix(500)))
        }
        let projects = items.map { Project(name: $0.name, database: database, folder: $0.folder) }
        return .listed(Listing(projects: projects, current: current))
    }

    /// The project to propose first: one named like a mounted shoot (exactly, then one name starting with the other),
    /// else the open one, else the first.
    public static func suggested(in projects: [Project], shootNames: [String], current: String?) -> Project? {
        let names = Set(shootNames.map { $0.lowercased() })
        let lowered = names.filter { !$0.isEmpty }
        return projects.first { names.contains($0.name.lowercased()) }
            ?? projects.first { p in let n = p.name.lowercased(); return !n.isEmpty && lowered.contains { $0.hasPrefix(n) || n.hasPrefix($0) } }
            ?? projects.first { $0.name == current }
            ?? projects.first
    }

    public static func list(runner: ResolveDesqueeze.Runner) async -> Outcome {
        do { return parse(try await runner(script)) }
        catch { return .failed(error.localizedDescription) }
    }
}
