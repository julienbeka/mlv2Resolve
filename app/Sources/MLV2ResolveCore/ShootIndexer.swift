import Foundation

/// Creates the engine's index of a shoot's clips before it is mounted. Mounted without it, the engine reads
/// every clip on the first listing and stops answering meanwhile: macOS then reports the volume as an
/// interrupted server connection.
public enum ShootIndexer {
    public struct Progress: Sendable, Equatable {
        public let done: Int, total: Int
        public init(done: Int, total: Int) { self.done = done; self.total = total }
    }

    /// Returns when every clip is indexed, the engine failed (the mount then builds what is missing) or the
    /// task was cancelled. `progress` is only called when clips are missing from the index.
    public typealias Run = @Sendable (_ shoot: Shoot, _ progress: @escaping @Sendable (Progress) -> Void) async -> Void

    public static func engine(mlvfs: URL, indexDir: URL, logDir: URL? = nil) -> Run {
        { shoot, progress in
            let p = Process()
            p.executableURL = mlvfs
            p.arguments = ["--mlv-dir=\(shoot.folder.path)", "--index-dir=\(indexDir.path)", "--index-only"]
            p.standardInput = FileHandle.nullDevice
            let log = logDir.flatMap { try? EngineLog.openForAppend(EngineLog.file(in: $0, name: MountPaths.sanitize(shoot.name))) }
            defer { try? log?.close() }
            p.standardError = log ?? FileHandle.nullDevice
            let output = Pipe()
            p.standardOutput = output
            let running = FoundationProcess(p)
            guard (try? p.run()) != nil else { return }
            await withTaskCancellationHandler {
                do {
                    for try await line in output.fileHandleForReading.bytes.lines {
                        if let step = parse(line) { progress(step) }
                    }
                } catch {}
            } onCancel: { running.terminate() }
        }
    }

    /// "INDEX <done> <total>"
    static func parse(_ line: String) -> Progress? {
        let f = line.split(separator: " ")
        guard f.count == 3, f[0] == "INDEX", let done = Int(f[1]), let total = Int(f[2]), total > 0, (0...total).contains(done)
        else { return nil }
        return Progress(done: done, total: total)
    }
}
