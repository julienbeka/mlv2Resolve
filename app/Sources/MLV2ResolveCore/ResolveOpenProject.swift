// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// The project open in Resolve and the mounts its media come from (`<mount root>/<name>/…`), offline clips included.
public enum ResolveOpenProject {
    public struct Identity: Equatable, Sendable {
        public let database: String
        public let name: String
    }

    /// A folder of the mount root and the clip folders (`<clip>MLV_1_…`) the project uses in it.
    public struct Mount: Equatable, Sendable {
        public let name: String
        public var clips: Set<String>

        /// Whether the shoot has one of these clips: two shoots may share a folder name.
        func matches(_ shoot: Shoot) -> Bool {
            let names = shoot.clips.map { $0.name.lowercased() }
            return clips.contains { dir in let d = dir.lowercased(); return names.contains { d.hasPrefix($0) } }
        }
    }

    public enum Outcome: Equatable, Sendable {
        /// `mounts` is nil when the project is the `known` one: its media were not read again.
        case open(Identity, mounts: [Mount]?)
        case noProject
        case unavailable
        case failed
    }

    /// - Parameter known: the project already handled; only its identity is read, which keeps repeated checks cheap.
    static func script(mountRoot: URL, known: Identity?) -> String {
        let url = Bundle.module.url(forResource: "resolve-current", withExtension: "lua")!
        let body = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        return """
        local ROOT=\(ResolveDesqueeze.luaString(AppState.prefix(mountRoot)))
        local KNOWN=\(ResolveDesqueeze.luaString(known.map { hex($0.database) + " " + hex($0.name) } ?? ""))

        """ + body
    }

    enum Relink: Equatable {
        case done(online: Int, offline: Int)
        /// Resolve is rendering: try again later.
        case busy
        /// Another project was opened meanwhile, or Resolve did not answer.
        case skipped
    }

    /// Relinks the project's offline media of `mounts` in place.
    static func relinkScript(mounts: [URL], project: Identity) -> String {
        let url = Bundle.module.url(forResource: "resolve-relink", withExtension: "lua")!
        let body = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        return """
        local ROOTS={\(mounts.map { ResolveDesqueeze.luaString(AppState.prefix($0)) }.joined(separator: ","))}
        local PROJECT=\(ResolveDesqueeze.luaString(hex(project.database) + " " + hex(project.name)))

        """ + body
    }

    static func parseRelink(_ output: String) -> Relink {
        for line in output.split(whereSeparator: \.isNewline) {
            let f = line.split(separator: " ")
            if f.first == "BUSY" { return .busy }
            if f.count == 3, f[0] == "RELINKED", let online = Int(f[1]), let offline = Int(f[2]) { return .done(online: online, offline: offline) }
        }
        return .skipped
    }

    static func hex(_ s: String) -> String { s.utf8.map { String(format: "%02x", $0) }.joined() }

    static func parse(_ output: String) -> Outcome {
        var identity: Identity?
        var mounts: [Mount] = []
        for line in output.split(whereSeparator: \.isNewline) {
            let f = line.split(separator: " ").map(String.init)
            switch f.first {
            case "NO_RESOLVE": return .unavailable
            case "NO_PROJECT": return .noProject
            case "PROJECT" where f.count == 3:
                guard let db = ResolveProjectStore.unhex(f[1]), let name = ResolveProjectStore.unhex(f[2]) else { return .failed }
                identity = Identity(database: db, name: name)
            case "MOUNT" where f.count == 3:
                guard let name = ResolveProjectStore.unhex(f[1]), let clip = ResolveProjectStore.unhex(f[2]) else { continue }
                if let i = mounts.firstIndex(where: { $0.name == name }) { mounts[i].clips.insert(clip) }
                else { mounts.append(Mount(name: name, clips: [clip])) }
            case "SAME": return identity.map { .open($0, mounts: nil) } ?? .failed
            case "DONE": return identity.map { .open($0, mounts: mounts) } ?? .failed
            default: continue
            }
        }
        return .failed
    }
}
