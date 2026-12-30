// SPDX-License-Identifier: GPL-3.0-or-later
import Combine
import CryptoKit
import Foundation

/// Gyro sync state of one clip, keyed by its standardized MLV path.
public enum ClipGyroState: Equatable, Sendable {
    case pending, running
    case synced(r2: Double, log: String, offsetMs: Double)
    /// A `.gyroflow` is there that mlv2Resolve did not write (e.g. made with Gyroflow / NiYien): left alone.
    case existing
    /// Motion sync refused, but placed from the camera/A1 clock offset learned on synced clips of the folder.
    /// Accurate to the clock's precision only: refine the sync in Gyroflow.
    case approximate(log: String, offsetMs: Double)
    case noLog, notEnoughMotion, ambiguous
    case failed(String)
}

/// Terminal states include clips needing attention: the counter measures finished work, not sync success.
public struct GyroProgress: Equatable, Sendable {
    public let total: Int
    public let completed: Int
    public var isActive: Bool { completed < total }
    public init(states: [ClipGyroState]) {
        total = states.count
        completed = states.filter { $0 != .pending && $0 != .running }.count
    }
}

/// Which lens profile went into a clip's `.gyroflow`.
public enum LensProfileKind: String, Sendable {
    /// Distortion-free profile computed from the focal length.
    case computed
    /// A calibrated profile imported for the lens.
    case calibrated
}

/// Background gyro sync: for every mounted shoot, finds the SenseFlow A1 logs of the chosen folder, syncs each
/// MLV clip and writes its `.gyroflow` next to the MLV (the running MLVFS mount then lists it in the clip folder).
///
/// Never changes MLV files or original gyro logs. Writes clip-sized log excerpts next to the MLV.
/// Owned legacy `.gyroflow` files are optimized on mount; other replacements require regeneration,
/// a lens or position change. The replaced file is first copied to
/// `<backupsRoot>/<shoot name>/<name>-<yyyyMMdd-HHmmss>.gyroflow`.
///
/// Persisted in `defaults` (paths are standardized, see `AppState.key`):
/// - `gyroLenses`: JSON `[Lens]`.
/// - `gyroShootLens` / `gyroClipLens`: `[path: lens UUID string]` (shoot folder / MLV path).
/// - `gyroShootPosition` / `gyroClipPosition`: `[path: MountingPosition.rawValue]`.
/// - `gyroDefaultPosition`: `MountingPosition.rawValue`, for shoots without their own position (default `.top`).
/// - `gyroSyncRefusalsV1`: unchanged no-log/motion/ambiguity outcomes, keyed by input fingerprints.
/// - `gyroWritten`: `[String]`, MLV paths whose `.gyroflow` mlv2Resolve wrote.
/// - `gyroWrittenMeta`: `[MLV path: ["r2": Double, "log": String, "offsetMs": Double, "profile": String]]`, to
///   restore `.synced` and tell which lens profile was used (`profile`: `LensProfileKind.rawValue`).
///
/// One job at a time per shoot (serial chain); different shoots run concurrently. Heavy work (log reading,
/// motion, solving, writing) runs off the main actor.
@MainActor
public final class GyroSyncCoordinator: ObservableObject {
    public typealias MotionRunner = @Sendable (URL) async throws -> [MotionSample]
    /// (motion, fps, log, searchMs) -> result; production calls `GyroSync.solve`.
    typealias Solver = @Sendable ([MotionSample], Double, A1Log, ClosedRange<Int>) throws -> SyncResult
    /// (mount point, MLV file) -> clip folder inside the mount.
    typealias ClipDirResolver = @Sendable (URL, URL) -> URL?

    enum Key {
        static let lenses = "gyroLenses"
        static let shootLens = "gyroShootLens"
        static let clipLens = "gyroClipLens"
        static let shootPosition = "gyroShootPosition"
        static let clipPosition = "gyroClipPosition"
        static let defaultPosition = "gyroDefaultPosition"
        static let written = "gyroWritten"
        static let meta = "gyroWrittenMeta"
        static let refusals = "gyroSyncRefusalsV1"
    }

    @Published public private(set) var states: [String: ClipGyroState] = [:]

    public var progress: GyroProgress { GyroProgress(states: Array(states.values)) }

    public var lenses: [Lens] {
        get {
            guard let d = defaults.data(forKey: Key.lenses) else { return [] }
            return (try? JSONDecoder().decode([Lens].self, from: d)) ?? []
        }
        set {
            objectWillChange.send()
            defaults.set(try? JSONEncoder().encode(newValue), forKey: Key.lenses)
        }
    }

    private let motionRunner: MotionRunner
    private let fullMotionRunner: MotionRunner?
    private let solver: Solver
    private let clipDirResolver: ClipDirResolver
    private let defaults: UserDefaults
    private let backupsRoot: URL

    private struct Context {
        let shoot: Shoot; let mountPoint: URL; let chosenFolder: URL
        /// Relative MLV path -> squeeze corrected from the shoot majority (`SqueezeFix`), as the engine serves it.
        let squeezeFixes: [String: Int]
    }
    /// Per shoot folder key.
    private var contexts: [String: Context] = [:]
    private var tails: [String: Task<Void, Never>] = [:]
    private var tasks: [String: [UUID: Task<Void, Never>]] = [:]
    /// Per chosen folder key: clips synced this session (log gyro dropped), for the clock skew.
    private var syncedByFolder: [String: [(clip: ClipTiming, log: A1Log, lagMs: Int)]] = [:]
    /// Per chosen folder key (internal for tests).
    var skews: [String: TimeInterval] = [:]
    /// Headers read for `clockOffset`, by clip path.
    private var clipTimings: [String: ClipTiming] = [:]
    /// Per chosen folder key: header-only logs by path, with the file size and date they were read at.
    private var logIndex: [String: [String: LogIndexEntry]] = [:]
    private let decodedLogs: DecodedLogCache

    /// Test hook: every (log, searchMs) handed to the solver.
    var onSolve: (@MainActor (URL, ClosedRange<Int>) -> Void)?

    public convenience init(motionRunner: @escaping MotionRunner, defaults: UserDefaults, backupsRoot: URL,
                            fullMotionRunner: MotionRunner? = nil) {
        self.init(motionRunner: motionRunner, defaults: defaults, backupsRoot: backupsRoot,
                  solver: { try GyroSync.solve(motion: $0, fps: $1, gyro: $2.gyro, rateHz: $2.rateHz, searchMs: $3) },
                  clipDirResolver: GyroSyncCoordinator.clipDir(mountPoint:mlv:), fullMotionRunner: fullMotionRunner)
    }

    /// - Parameter logReader: decodes a full log (production: `A1Log.read`); only candidate logs are decoded,
    ///   the last two are kept.
    init(motionRunner: @escaping MotionRunner, defaults: UserDefaults, backupsRoot: URL,
         solver: @escaping Solver, clipDirResolver: @escaping ClipDirResolver,
         logReader: @escaping @Sendable (URL) throws -> A1Log = A1Log.read,
         fullMotionRunner: MotionRunner? = nil) {
        decodedLogs = DecodedLogCache(capacity: 2, reader: logReader)
        self.motionRunner = motionRunner
        self.fullMotionRunner = fullMotionRunner
        self.defaults = defaults
        self.backupsRoot = backupsRoot
        self.solver = solver
        self.clipDirResolver = clipDirResolver
    }

    // MARK: Settings

    /// Key of a shoot in the settings and `states` APIs (standardized folder path).
    public static func key(of shoot: Shoot) -> String { AppState.key(shoot.folder) }
    /// Key of a clip in the settings and `states` APIs (standardized path of its first MLV file).
    public static func key(of clip: Clip) -> String? { clip.files.first.map(AppState.key) }

    /// Position of the shoots that have none of their own. Changing it only affects clips synced afterwards
    /// (files already written are kept).
    public var defaultPosition: MountingPosition {
        get { defaults.string(forKey: Key.defaultPosition).flatMap(MountingPosition.init(rawValue:)) ?? .top }
        set {
            objectWillChange.send()
            defaults.set(newValue.rawValue, forKey: Key.defaultPosition)
        }
    }

    public func defaultLens(forShoot shoot: String) -> Lens? { lens(id: dict(Key.shootLens)[shoot]) }

    /// Regenerates the shoot's clips that use the default lens and whose file mlv2Resolve wrote; `.existing` stay.
    public func setDefaultLens(_ lens: Lens?, forShoot shoot: String) {
        setEntry(Key.shootLens, shoot, lens?.id.uuidString)
        shootDefaultsChanged(shoot, overridden: { self.dict(Key.clipLens)[$0] != nil })
    }

    /// The clip's own lens (nil: it uses the shoot's default).
    public func ownLens(forClip clip: String) -> Lens? { lens(id: dict(Key.clipLens)[clip]) }

    public func lens(forClip clip: String) -> Lens? {
        if let own = lens(id: dict(Key.clipLens)[clip]) { return own }
        return shootKey(ofClip: clip).flatMap(defaultLens(forShoot:))
    }

    /// Explicit regeneration of that clip (backup first if a file is there).
    public func setLens(_ lens: Lens?, forClip clip: String) {
        setEntry(Key.clipLens, clip, lens?.id.uuidString)
        clipSettingChanged(clip)
    }

    public func position(forShoot shoot: String) -> MountingPosition {
        dict(Key.shootPosition)[shoot].flatMap(MountingPosition.init(rawValue:)) ?? defaultPosition
    }

    public func setPosition(_ p: MountingPosition, forShoot shoot: String) {
        setEntry(Key.shootPosition, shoot, p.rawValue)
        shootDefaultsChanged(shoot, overridden: { self.dict(Key.clipPosition)[$0] != nil })
    }

    /// The clip's own position (nil: it uses the shoot's).
    public func ownPosition(forClip clip: String) -> MountingPosition? {
        dict(Key.clipPosition)[clip].flatMap(MountingPosition.init(rawValue:))
    }

    public func position(forClip clip: String) -> MountingPosition {
        if let p = ownPosition(forClip: clip) { return p }
        return shootKey(ofClip: clip).map(position(forShoot:)) ?? defaultPosition
    }

    /// nil: back to the shoot's position. Regenerates that clip.
    public func setPosition(_ p: MountingPosition?, forClip clip: String) {
        setEntry(Key.clipPosition, clip, p?.rawValue)
        clipSettingChanged(clip)
    }

    /// Removes a lens and the shoot/clip choices pointing to it, then re-evaluates the mounted clips that used
    /// it: files mlv2Resolve wrote are rewritten with the lens that now applies (backup first), or the clip reports
    /// that a lens is needed. Files mlv2Resolve did not write are left alone.
    public func removeLens(id: UUID) {
        var affected: [String: [String]] = [:]
        for (k, ctx) in contexts {
            let clips = ctx.shoot.clips.compactMap { $0.files.first.map(AppState.key) }
                .filter { lens(forClip: $0)?.id == id }
            if !clips.isEmpty { affected[k] = clips }
        }
        lenses.removeAll { $0.id == id }
        for key in [Key.shootLens, Key.clipLens] {
            objectWillChange.send()
            defaults.set(dict(key).filter { $0.value != id.uuidString }, forKey: key)
        }
        let w = written
        for (k, clips) in affected {
            for c in clips { states[c] = .pending }
            schedule(k, clips: clips, force: Set(clips.filter(w.contains)))
        }
    }

    /// The lens profile used for the clip's last `.gyroflow` written by mlv2Resolve (nil: none written).
    public func profileKind(forClip clip: String) -> LensProfileKind? {
        guard written.contains(clip), let m = defaults.dictionary(forKey: Key.meta)?[clip] as? [String: Any] else {
            return nil
        }
        return (m["profile"] as? String).flatMap(LensProfileKind.init(rawValue:))
    }

    /// A `.gyroflow` mlv2Resolve did not write sits next to the clip's MLV: replacing it needs the user's consent.
    public func hasForeignGyroflow(clip: String) -> Bool {
        guard !written.contains(clip) else { return false }
        return Self.gyroflowExists(mlv: URL(fileURLWithPath: clip))
    }

    /// Whether the MLV's folder holds a `<clip folder>_000000.gyroflow` for it (clip folder named
    /// `<MLV basename><MLV extension>_1_…`, see `clipDir(mountPoint:mlv:)`).
    nonisolated static func gyroflowExists(mlv: URL) -> Bool {
        let prefix = mlv.deletingPathExtension().lastPathComponent + mlv.pathExtension + "_1_"
        let suffix = GyroflowProject.fileName(clipDir: "")
        let names = (try? FileManager.default.contentsOfDirectory(atPath: mlv.deletingLastPathComponent().path)) ?? []
        return names.contains { $0.hasPrefix(prefix) && $0.hasSuffix(suffix) }
    }

    // MARK: Mount events

    /// Syncs every clip of the shoot; returns when that job is done (or cancelled).
    /// - Parameter squeezeFixes: the mount's header corrections (`SqueezeFix.Analysis.squeezeByName`).
    public func shootMounted(_ shoot: Shoot, mountPoint: URL, chosenFolder: URL,
                             squeezeFixes: [String: Int] = [:]) async {
        let k = AppState.key(shoot.folder)
        contexts[k] = Context(shoot: shoot, mountPoint: mountPoint, chosenFolder: chosenFolder,
                              squeezeFixes: squeezeFixes)
        adoptRelocatedDefaults(of: shoot)
        let clips = shoot.clips.compactMap { $0.files.first.map(AppState.key) }
        for c in clips where !isActive(states[c]) { states[c] = .pending }
        await enqueue(k, clips: clips, force: [])
    }

    /// Cancels the shoot's jobs: a clip in flight writes nothing unless its atomic write had already started
    /// (that complete file is then recorded as mlv2Resolve's). Its clips leave `states`.
    public func shootUnmounted(_ shoot: Shoot) {
        shootUnmounted(folder: AppState.key(shoot.folder), clips: shoot.clips)
    }

    /// Same, by standardized shoot folder path (for shoots whose `Shoot` value is no longer at hand).
    public func shootUnmounted(folder k: String) {
        shootUnmounted(folder: k, clips: contexts[k]?.shoot.clips ?? [])
    }

    private func shootUnmounted(folder k: String, clips: [Clip]) {
        contexts[k] = nil
        tails[k] = nil
        for t in (tasks.removeValue(forKey: k) ?? [:]).values { t.cancel() }
        for c in clips.compactMap({ $0.files.first.map(AppState.key) }) { states[c] = nil }
    }

    /// Rewrites the clip's `.gyroflow` (old one backed up). No-op if its shoot is not mounted.
    public func regenerate(clip: String) async {
        guard let k = shootKey(ofClip: clip) else { return }
        states[clip] = .pending
        await enqueue(k, clips: [clip], force: [clip])
    }

    /// Waits until no job is queued, including jobs scheduled while waiting.
    public func idle() async {
        while let t = tasks.values.lazy.flatMap(\.values).first { await t.value }
    }

    // MARK: Jobs

    private func clipSettingChanged(_ clip: String) {
        guard let k = shootKey(ofClip: clip) else { return }
        states[clip] = .pending
        schedule(k, clips: [clip], force: [clip])
    }

    private func shootDefaultsChanged(_ shoot: String, overridden: @escaping (String) -> Bool) {
        guard let ctx = contexts[shoot] else { return }
        let written = Set(defaults.stringArray(forKey: Key.written) ?? [])
        let clips = ctx.shoot.clips.compactMap { $0.files.first.map(AppState.key) }
        let force = Set(clips.filter { written.contains($0) && !overridden($0) })
        for c in clips where force.contains(c) || !isSettled(states[c]) { states[c] = .pending }
        schedule(shoot, clips: clips, force: force)
    }

    private func isActive(_ s: ClipGyroState?) -> Bool { s == .running || s == .pending }
    /// Already handled and not to redo without force (`.failed` etc. are retried).
    private func isSettled(_ s: ClipGyroState?) -> Bool {
        switch s { case .synced?, .existing?: return true; default: return false }
    }

    private func enqueue(_ shoot: String, clips: [String], force: Set<String>) async {
        await schedule(shoot, clips: clips, force: force).value
    }

    @discardableResult
    private func schedule(_ shoot: String, clips: [String], force: Set<String>) -> Task<Void, Never> {
        let prev = tails[shoot]
        let id = UUID()
        let task = Task { [weak self] in
            await prev?.value
            guard let self else { return }
            defer {
                self.tasks[shoot]?[id] = nil
                if self.tasks[shoot]?.isEmpty == true { self.tasks[shoot] = nil }
            }
            guard !Task.isCancelled else { return }
            await self.run(shoot, clips: clips, force: force)
        }
        tails[shoot] = task
        tasks[shoot, default: [:]][id] = task
        return task
    }

    private func run(_ shootKey: String, clips: [String], force: Set<String>) async {
        if let ctx = contexts[shootKey] { await refreshLogIndex(ctx.chosenFolder) }
        for clip in clips {
            guard !Task.isCancelled, let ctx = contexts[shootKey] else { return }
            guard let mlv = ctx.shoot.clips.first(where: { $0.files.first.map(AppState.key) == clip })?.files.first
            else { continue }
            await process(clip: clip, mlv: mlv, ctx: ctx, force: force.contains(clip),
                          squeezeFix: ctx.squeezeFixes[SqueezeFix.relativeName(of: mlv, in: ctx.shoot.folder)])
        }
        // After the whole pass, so clips refused before a later clip taught the clock offset are placed too.
        for clip in clips {
            guard !Task.isCancelled, let ctx = contexts[shootKey] else { return }
            guard states[clip] == .ambiguous || states[clip] == .notEnoughMotion,
                  let mlv = ctx.shoot.clips.first(where: { $0.files.first.map(AppState.key) == clip })?.files.first
            else { continue }
            await placeApproximately(clip: clip, mlv: mlv, ctx: ctx, force: force.contains(clip),
                                     squeezeFix: ctx.squeezeFixes[SqueezeFix.relativeName(of: mlv, in: ctx.shoot.folder)])
        }
    }

    /// Writes a clock-placed `.gyroflow` for a refused clip when synced clips of the folder give the clock offset.
    /// `force` (explicit regeneration) replaces an existing file, after a backup.
    private func placeApproximately(clip: String, mlv: URL, ctx: Context, force: Bool, squeezeFix: Int?) async {
        let folderKey = AppState.key(ctx.chosenFolder)
        guard let clock = await clockOffset(for: clip, mlv: mlv, folderKey: folderKey, ctx: ctx), let lens = lens(forClip: clip) else { return }
        let resolver = clipDirResolver, mountPoint = ctx.mountPoint
        guard let clipDir = await Self.offMain({ resolver(mountPoint, mlv) }) else { return }
        let dest = mlv.deletingLastPathComponent()
            .appendingPathComponent(GyroflowProject.fileName(clipDir: clipDir.lastPathComponent))
        // Never replace a file unasked: a refused clip has none unless someone saved one meanwhile.
        guard force || !FileManager.default.fileExists(atPath: dest.path) else { return }
        let logs = (logIndex[folderKey] ?? [:]).values.map(\.log).sorted { $0.url.path < $1.url.path }
        let job = Job(mlv: mlv, squeezeFix: squeezeFix, clipDir: clipDir, dest: dest, force: force, lens: lens,
                      position: position(forClip: clip), logs: logs, decodedLogs: decodedLogs, clock: clock,
                      backupDir: backupsRoot.appendingPathComponent(MountPaths.sanitize(ctx.shoot.name), isDirectory: true),
                      motionRunner: motionRunner, fullMotionRunner: fullMotionRunner, solver: solver)
        guard let outcome = await job.placeApproximately(skew: clock.skew),
              !Task.isCancelled, contexts[AppState.key(ctx.shoot.folder)] != nil else { return }
        if case .approximate = outcome.state { recordWritten(clip, outcome.state, profile: outcome.profile) }
        if case .failed = outcome.state { return }  // keep the refusal visible; the cause is in the log write
        states[clip] = outcome.state
    }

    /// Clock offset expected for a clip: from the synced clips shot around it, this session or earlier (`isLocal`);
    /// with too few of them, the offset of the whole folder.
    private func clockOffset(for clip: String, mlv: URL, folderKey: String, ctx: Context) async -> ClockOffset? {
        let logsByName = Dictionary((logIndex[folderKey] ?? [:]).values.map { ($0.log.url.lastPathComponent, $0.log) },
                                    uniquingKeysWith: { a, _ in a })
        let synced: [(mlv: URL, log: A1Log, lagMs: Int)] = ctx.shoot.clips.compactMap { c in
            guard let mlv = c.files.first, AppState.key(mlv) != clip,
                  case let .synced(_, name, offsetMs)? = meta(AppState.key(mlv)),
                  let log = logsByName[name] else { return nil }
            return (mlv, log, Int((-offsetMs).rounded()))
        }
        let known = clipTimings
        let (own, timings) = await Self.offMain { () -> (ClipTiming?, [String: ClipTiming]) in
            var timings: [String: ClipTiming] = [:]
            for e in synced { timings[AppState.key(e.mlv)] = known[AppState.key(e.mlv)] ?? MLVHeader.timing(of: e.mlv) }
            return (known[clip] ?? MLVHeader.timing(of: mlv), timings)
        }
        clipTimings.merge(timings) { $1 }
        var entries = synced.compactMap { e in timings[AppState.key(e.mlv)].map { (clip: $0, log: e.log, lagMs: e.lagMs) } }
        // Clips of the folder's other shoots synced this session.
        let starts = Set(entries.map(\.clip.start) + [own?.start].compactMap { $0 })
        entries += (syncedByFolder[folderKey] ?? []).filter { !starts.contains($0.clip.start) }
        if let own, let skew = LogMatcher.localSkew(at: own.start, entries) { return ClockOffset(skew: skew, isLocal: true) }
        return (skews[folderKey] ?? LogMatcher.estimateSkew(entries)).map { ClockOffset(skew: $0, isLocal: false) }
    }

    private func process(clip: String, mlv: URL, ctx: Context, force: Bool, squeezeFix: Int?) async {
        let resolver = clipDirResolver, mountPoint = ctx.mountPoint
        guard let clipDir = await Self.offMain({ resolver(mountPoint, mlv) }) else {
            states[clip] = .failed(String(localized: "Clip folder not found in the mount", bundle: L10n.bundle))
            return
        }
        if Task.isCancelled { return }
        let folderKey = AppState.key(ctx.chosenFolder)
        let former = adoptRelocated(clip, chosenFolder: ctx.chosenFolder,
                                    logNames: Set((logIndex[folderKey] ?? [:]).values.map { $0.log.url.lastPathComponent }))
        let dest = mlv.deletingLastPathComponent()
            .appendingPathComponent(GyroflowProject.fileName(clipDir: clipDir.lastPathComponent))
        let exists = FileManager.default.fileExists(atPath: dest.path)
        if !exists && written.contains(clip) { unrecordWritten(clip) }  // our file is gone: forget it
        if exists && !force {
            let owned = written.contains(clip)
            // Files moved from another folder/Mac may not be in the local ownership registry.
            // Only rebase verified mlv2Resolve excerpts in that case; leave other sidecars alone.
            // This is validation/migration of an existing result, not another motion analysis.
            states[clip] = owned ? (meta(clip) ?? .existing) : .existing
            let backup = backupsRoot.appendingPathComponent(MountPaths.sanitize(ctx.shoot.name), isDirectory: true)
            let migration = Task.detached { try GyroLogExcerpt.migrate(at: dest, backupDirectory: backup, relocateOnly: !owned) }
            let result = await withTaskCancellationHandler(operation: { await migration.result },
                                                          onCancel: { migration.cancel() })
            guard !Task.isCancelled, contexts[AppState.key(ctx.shoot.folder)] != nil else { return }
            switch result {
            case .success: states[clip] = owned ? (meta(clip) ?? .existing) : .existing
            case .failure(let error):
                states[clip] = .failed(String(localized: "Couldn't optimize the gyro log: \(error.localizedDescription)", bundle: L10n.bundle))
            }
            return
        }
        guard let lens = lens(forClip: clip) else {
            states[clip] = .failed(String(localized: "Choose a lens for this shoot", bundle: L10n.bundle))
            return
        }
        let position = position(forClip: clip)
        let logEntries = Array((logIndex[folderKey] ?? [:]).values)
        let sourceFiles = ctx.shoot.clips.first(where: { $0.files.first == mlv })?.files ?? [mlv]
        let root = AppState.key(ctx.chosenFolder)
        let formerRoot = former.flatMap { Self.formerRoot(clip: clip, former: $0, root: root) }
        let signatures = await Self.offMain {
            let sign = { (version: String, path: @escaping (URL) -> String) in
                Self.refusalSignature(version: version, files: sourceFiles, lens: lens, position: position,
                                      squeezeFix: squeezeFix, logs: logEntries, path: path)
            }
            // Current (relative paths: survives moving the folder), then the 0.2.28 and earlier
            // signatures with absolute paths, here and in the folder the clip was moved from.
            var all = [sign("2") { SqueezeFix.relativeName(of: $0, in: URL(fileURLWithPath: root)) },
                       sign("1") { $0.path }]
            if let formerRoot {
                all.append(sign("1") { formerRoot + String(AppState.key($0).dropFirst(root.count)) })
            }
            return all
        }
        guard !Task.isCancelled, contexts[AppState.key(ctx.shoot.folder)] != nil else { return }
        let signature = signatures[0]
        if !force, let cached = cachedRefusal(clip, former: former, signatures: signatures.compactMap { $0 }) {
            storeRefusal(clip, state: cached, signature: signature)
            states[clip] = cached
            return
        }
        states[clip] = .running
        let clock = await clockOffset(for: clip, mlv: mlv, folderKey: folderKey, ctx: ctx)
        let logs = (logIndex[folderKey] ?? [:]).values.map(\.log).sorted { $0.url.path < $1.url.path }
        let job = Job(mlv: mlv, squeezeFix: squeezeFix, clipDir: clipDir, dest: dest, force: force, lens: lens, position: position,
                      logs: logs, decodedLogs: decodedLogs, clock: clock,
                      backupDir: backupsRoot.appendingPathComponent(MountPaths.sanitize(ctx.shoot.name), isDirectory: true),
                      motionRunner: motionRunner, fullMotionRunner: fullMotionRunner, solver: solver)
        let hook = onSolve
        var observer: (@Sendable (URL, ClosedRange<Int>) async -> Void)?
        if let hook { observer = { url, r in await hook(url, r) } }
        let outcome = await job.run(onSolve: observer)
        // Unmounted meanwhile (the file, if any, was written before the cancel was seen: atomic, complete).
        if Task.isCancelled || contexts[AppState.key(ctx.shoot.folder)] == nil {
            if case .synced = outcome.state { recordWritten(clip, outcome.state, profile: outcome.profile) }
            return
        }
        // Recorded first, so views refreshed by `states` read the new profile kind.
        if case .synced = outcome.state { recordWritten(clip, outcome.state, profile: outcome.profile) }
        storeRefusal(clip, state: outcome.state, signature: signature)
        states[clip] = outcome.state
        if let entry = outcome.skewEntry {
            syncedByFolder[folderKey, default: []].append(entry)
            skews[folderKey] = LogMatcher.estimateSkew(syncedByFolder[folderKey] ?? [])
        }
        // Settings changed while this clip was computed: redo it with the new ones.
        if case .synced = outcome.state, self.lens(forClip: clip) != lens || self.position(forClip: clip) != position,
           let k = shootKey(ofClip: clip) {
            states[clip] = .pending
            schedule(k, clips: [clip], force: [clip])
        }
    }

    /// Rescans the chosen folder's logs; only new or changed files get their header read.
    private func refreshLogIndex(_ folder: URL) async {
        let k = AppState.key(folder)
        let old = logIndex[k] ?? [:]
        logIndex[k] = await Self.offMain { Self.scanLogs(folder, old: old) }
    }

    nonisolated static func scanLogs(_ folder: URL, old: [String: LogIndexEntry]) -> [String: LogIndexEntry] {
        var out: [String: LogIndexEntry] = [:]
        for url in A1Log.find(in: folder) {
            let v = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let size = v?.fileSize ?? -1, date = v?.contentModificationDate
            if let e = old[url.path], e.size == size, e.modified == date { out[url.path] = e; continue }
            guard let log = try? A1Log.headerOnly(url) else { continue }
            out[url.path] = LogIndexEntry(log: log, size: size, modified: date)
        }
        return out
    }

    // MARK: Persistence

    /// Only deterministic refusals are cached; transient failures and cancellations are retried.
    /// The clip's refusal, else the one stored under its former path (`adoptRelocated`), when its signature is one of
    /// `signatures`.
    private func cachedRefusal(_ clip: String, former: String?, signatures: [String]) -> ClipGyroState? {
        let entries = defaults.dictionary(forKey: Key.refusals) ?? [:]
        guard let entry = (entries[clip] ?? former.flatMap { entries[$0] }) as? [String: String],
              let signature = entry["signature"], signatures.contains(signature) else { return nil }
        switch entry["state"] {
        case "noLog": return .noLog
        case "notEnoughMotion": return .notEnoughMotion
        case "ambiguous": return .ambiguous
        default: return nil
        }
    }

    private func storeRefusal(_ clip: String, state: ClipGyroState, signature: String?) {
        var entries = defaults.dictionary(forKey: Key.refusals) ?? [:]
        let name: String?
        switch state {
        case .noLog: name = "noLog"
        case .notEnoughMotion: name = "notEnoughMotion"
        case .ambiguous: name = "ambiguous"
        default: name = nil
        }
        if let name, let signature { entries[clip] = ["signature": signature, "state": name] }
        else { entries[clip] = nil }
        defaults.set(entries, forKey: Key.refusals)
    }

    /// Size/date checks avoid reading RAW data; all split MLV segments and candidate logs participate.
    /// `path` names files in it: version 2 uses paths relative to the chosen folder, version 1 absolute ones.
    nonisolated private static func refusalSignature(version: String, files: [URL], lens: Lens, position: MountingPosition,
                                                      squeezeFix: Int?, logs: [LogIndexEntry],
                                                      path: (URL) -> String) -> String? {
        var components: [String] = [version, position.rawValue, String(squeezeFix ?? 0)]
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard let lensData = try? encoder.encode(lens) else { return nil }
        components.append(lensData.base64EncodedString())
        for file in files.sorted(by: { $0.path < $1.path }) {
            // URL resource values may be cached on a reused Shoot; always stat a fresh URL.
            guard let attrs = try? URL(fileURLWithPath: file.path).resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
                  let size = attrs.fileSize, let date = attrs.contentModificationDate else { return nil }
            components += [path(file), String(size), String(date.timeIntervalSince1970)]
        }
        for entry in logs.sorted(by: { $0.log.url.path < $1.log.url.path }) {
            guard let date = entry.modified, entry.size >= 0 else { return nil }
            components += [path(entry.log.url), String(entry.size), String(date.timeIntervalSince1970)]
        }
        guard let data = try? encoder.encode(components) else { return nil }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// A shoot moved or copied elsewhere (another folder, disk or Mac) keeps its clips' results and settings
    /// under their former paths. When the clip has none under its own path, copies them from a former path that
    /// no longer exists and ends with the same MLV file name (the same path below the chosen folder first).
    /// A recorded `.gyroflow` is only taken over when its gyro log is among the chosen folder's logs.
    /// Returns the former path whose refusal may apply (checked later against its signature).
    private func adoptRelocated(_ clip: String, chosenFolder: URL, logNames: Set<String>) -> String? {
        let relative = "/" + SqueezeFix.relativeName(of: URL(fileURLWithPath: clip), in: chosenFolder)
        let name = (clip as NSString).lastPathComponent
        func former<C: Collection<String>>(in keys: C, where accept: (String) -> Bool = { _ in true }) -> String? {
            keys.filter {
                $0 != clip && ($0 as NSString).lastPathComponent == name
                    && !FileManager.default.fileExists(atPath: $0) && accept($0)
            }.min { a, b in
                let ra = a.hasSuffix(relative), rb = b.hasSuffix(relative)
                return ra != rb ? ra : a < b
            }
        }
        let w = written
        if !w.contains(clip) {
            var m = defaults.dictionary(forKey: Key.meta) ?? [:]
            let old = former(in: w) { old in
                ((m[old] as? [String: Any])?["log"] as? String).map(logNames.contains) ?? false
            }
            if let old {
                m[clip] = m[old]
                defaults.set(m, forKey: Key.meta)
                defaults.set(w.union([clip]).sorted(), forKey: Key.written)
            }
        }
        for key in [Key.clipLens, Key.clipPosition] where dict(key)[clip] == nil {
            let d = dict(key)
            if let old = former(in: d.keys), let value = d[old] { setEntry(key, clip, value) }
        }
        let refusals = defaults.dictionary(forKey: Key.refusals) ?? [:]
        return refusals[clip] == nil ? former(in: refusals.keys) : nil
    }

    /// Whether at least half of the shoot's clips have results recorded in `folder`: the shoot was there before.
    func hasResults(for shoot: Shoot, in folder: String) -> Bool {
        let names = shoot.clips.compactMap { $0.files.first.map { SqueezeFix.relativeName(of: $0, in: shoot.folder) } }
        let known = written.union((defaults.dictionary(forKey: Key.refusals) ?? [:]).keys)
        let matches = names.filter { known.contains(folder + "/" + $0) }.count
        return matches > 0 && matches * 2 >= names.count
    }

    /// A shoot moved or copied elsewhere keeps its default lens and position. Without them the user would choose
    /// the lens again, which regenerates every clip (`shootDefaultsChanged`). The former folder no longer exists
    /// and has results for at least half of the shoot's clips; the one with the most wins, and equally good
    /// folders with different settings are ignored.
    private func adoptRelocatedDefaults(of shoot: Shoot) {
        let k = AppState.key(shoot.folder)
        let lensIDs = dict(Key.shootLens), positions = dict(Key.shootPosition)
        guard lensIDs[k] == nil else { return }
        let names = shoot.clips.compactMap { $0.files.first.map { SqueezeFix.relativeName(of: $0, in: shoot.folder) } }
        let known = written.union((defaults.dictionary(forKey: Key.refusals) ?? [:]).keys)
        let formers = lensIDs.keys
            .filter { $0 != k && lens(id: lensIDs[$0]) != nil && !FileManager.default.fileExists(atPath: $0) }
            .map { old in (folder: old, matches: names.filter { known.contains(old + "/" + $0) }.count) }
        guard let most = formers.map(\.matches).max(), most > 0, most * 2 >= names.count else { return }
        let best = formers.filter { $0.matches == most }.map(\.folder)
        guard let old = best.first,
              best.allSatisfy({ lensIDs[$0] == lensIDs[old] && positions[$0] == positions[old] }) else { return }
        setEntry(Key.shootLens, k, lensIDs[old])
        if positions[k] == nil, let position = positions[old] { setEntry(Key.shootPosition, k, position) }
    }

    /// The folder a moved clip was in, matching `root` (the chosen folder): `former` minus the clip's path below `root`.
    nonisolated static func formerRoot(clip: String, former: String, root: String) -> String? {
        let prefix = root.hasSuffix("/") ? root : root + "/"
        guard clip.hasPrefix(prefix) else { return nil }
        let relative = "/" + clip.dropFirst(prefix.count)
        return former.hasSuffix(relative) ? String(former.dropLast(relative.count)) : nil
    }

    private var written: Set<String> { Set(defaults.stringArray(forKey: Key.written) ?? []) }

    private func recordWritten(_ clip: String, _ s: ClipGyroState, profile: LensProfileKind) {
        let entry: [String: Any]
        switch s {
        case let .synced(r2, log, offsetMs): entry = ["r2": r2, "log": log, "offsetMs": offsetMs, "profile": profile.rawValue]
        case let .approximate(log, offsetMs): entry = ["approximate": true, "log": log, "offsetMs": offsetMs, "profile": profile.rawValue]
        default: return
        }
        var w = written; w.insert(clip)
        defaults.set(w.sorted(), forKey: Key.written)
        var m = defaults.dictionary(forKey: Key.meta) ?? [:]
        m[clip] = entry
        defaults.set(m, forKey: Key.meta)
    }

    private func unrecordWritten(_ clip: String) {
        var w = written; w.remove(clip)
        defaults.set(w.sorted(), forKey: Key.written)
        var m = defaults.dictionary(forKey: Key.meta) ?? [:]
        m[clip] = nil
        defaults.set(m, forKey: Key.meta)
    }

    private func meta(_ clip: String) -> ClipGyroState? {
        guard let m = defaults.dictionary(forKey: Key.meta)?[clip] as? [String: Any],
              let log = m["log"] as? String, let off = m["offsetMs"] as? Double else { return nil }
        if m["approximate"] as? Bool == true { return .approximate(log: log, offsetMs: off) }
        guard let r2 = m["r2"] as? Double else { return nil }
        return .synced(r2: r2, log: log, offsetMs: off)
    }

    private func dict(_ key: String) -> [String: String] {
        defaults.dictionary(forKey: key) as? [String: String] ?? [:]
    }

    private func setEntry(_ key: String, _ path: String, _ value: String?) {
        objectWillChange.send()
        var d = dict(key); d[path] = value
        defaults.set(d, forKey: key)
    }

    private func lens(id: String?) -> Lens? {
        guard let id else { return nil }
        return lenses.first { $0.id.uuidString == id }
    }

    /// The mounted shoot holding that MLV path.
    private func shootKey(ofClip clip: String) -> String? {
        contexts.first { $0.value.shoot.clips.contains { $0.files.first.map(AppState.key) == clip } }?.key
    }

    nonisolated private static func offMain<T: Sendable>(_ f: @escaping @Sendable () -> T) async -> T {
        await Task.detached { f() }.value
    }

    // MARK: Clip folder

    /// The clip folder MLVFS shows for `mlv`: the directory of the mount whose name starts with
    /// `<MLV basename><MLV extension>_1_`, as the engine names it with `--resolve-naming`
    /// (`%s%s_1_<date>_0001_C0000`, e.g. `M29-0615MLV_1_2026-08-29_0001_C0000`).
    nonisolated static func clipDir(mountPoint: URL, mlv: URL) -> URL? {
        clipDir(mountPoint: mountPoint, mlv: mlv,
                names: (try? FileManager.default.contentsOfDirectory(atPath: mountPoint.path)) ?? [])
    }

    /// Same, from a listing of the mount already read.
    nonisolated static func clipDir(mountPoint: URL, mlv: URL, names: [String]) -> URL? {
        let prefix = mlv.deletingPathExtension().lastPathComponent + mlv.pathExtension + "_1_"
        return names.sorted().first { $0.hasPrefix(prefix) }
            .map { mountPoint.appendingPathComponent($0, isDirectory: true) }
    }

    // MARK: Production motion runner

    /// Runs `binary <clip.MLV>` and parses its `frame,dx,dy,peak` CSV. Throws on a non-zero exit (message = last
    /// stderr line); terminates the process when the task is cancelled.
    public nonisolated static func mlvmotionRunner(binary: URL, sampled: Bool = false) -> MotionRunner {
        { mlv in try await runMotion(binary: binary, mlv: mlv, sampled: sampled) }
    }

    struct MotionError: Error, LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// The process plus a cancelled flag, so a cancel that lands before `run()` still stops it.
    private final class ProcessBox: @unchecked Sendable {
        let process = Process()
        private let lock = NSLock()
        private var cancelled = false
        func cancel() {
            lock.lock(); defer { lock.unlock() }
            cancelled = true
            if process.isRunning { process.terminate() }
        }
        /// Called right after `run()`: terminates the process if a cancel came first.
        func checkAfterLaunch() {
            lock.lock(); defer { lock.unlock() }
            if cancelled, process.isRunning { process.terminate() }
        }
    }

    nonisolated static func runMotion(binary: URL, mlv: URL, sampled: Bool = false) async throws -> [MotionSample] {
        let fm = FileManager.default
        guard fm.isExecutableFile(atPath: binary.path) else {
            throw MotionError(message: String(localized: "The motion analyzer (mlvmotion) is missing from the app. Reinstall mlv2Resolve.", bundle: L10n.bundle))
        }
        let tmp = fm.temporaryDirectory
        let outURL = tmp.appendingPathComponent("mlvmotion-\(UUID().uuidString).csv")
        let errURL = tmp.appendingPathComponent("mlvmotion-\(UUID().uuidString).err")
        fm.createFile(atPath: outURL.path, contents: nil)
        fm.createFile(atPath: errURL.path, contents: nil)
        defer { try? fm.removeItem(at: outURL); try? fm.removeItem(at: errURL) }
        let out = try FileHandle(forWritingTo: outURL), err = try FileHandle(forWritingTo: errURL)
        defer { try? out.close(); try? err.close() }

        let box = ProcessBox()
        let p = box.process
        p.executableURL = binary
        p.arguments = [mlv.path] + (sampled ? ["--sampled"] : [])
        p.standardOutput = out
        p.standardError = err
        p.standardInput = FileHandle.nullDevice
        let status: Int32 = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Int32, Error>) in
                p.terminationHandler = { c.resume(returning: $0.terminationStatus) }
                do { try p.run(); box.checkAfterLaunch() } catch { p.terminationHandler = nil; c.resume(throwing: error) }
            }
        } onCancel: {
            box.cancel()
        }
        try Task.checkCancellation()
        guard status == 0 else {
            let text = (try? String(contentsOf: errURL, encoding: .utf8)) ?? ""
            let line = text.split(separator: "\n").last.map(String.init) ?? "mlvmotion exited with status \(status)"
            throw MotionError(message: line)
        }
        return parseCSV((try? String(contentsOf: outURL, encoding: .utf8)) ?? "")
    }

    nonisolated static func parseCSV(_ text: String) -> [MotionSample] {
        text.split(whereSeparator: \.isNewline).compactMap { line in
            let f = line.split(separator: ",")
            guard f.count == 4, let frame = Int(f[0]), let dx = Double(f[1]), let dy = Double(f[2]),
                  let peak = Double(f[3]) else { return nil }  // header and junk skipped
            return MotionSample(frame: frame, dx: dx, dy: dy, peak: peak)
        }
    }
}

/// The off-main work for one clip.
private struct Job: Sendable {
    let mlv: URL
    /// Corrected horizontal squeeze when the clip's header is known wrong (`SqueezeFix`), else nil.
    let squeezeFix: Int?
    let clipDir: URL, dest: URL
    /// Explicit regeneration: an existing file is replaced (after a backup).
    let force: Bool
    let lens: Lens
    let position: MountingPosition
    /// Header-only logs of the chosen folder; candidates are decoded through `decodedLogs`.
    let logs: [A1Log]
    let decodedLogs: DecodedLogCache
    let clock: ClockOffset?
    let backupDir: URL
    let motionRunner: GyroSyncCoordinator.MotionRunner
    let fullMotionRunner: GyroSyncCoordinator.MotionRunner?
    let solver: GyroSyncCoordinator.Solver

    struct Outcome: Sendable {
        var state: ClipGyroState
        var skewEntry: (clip: ClipTiming, log: A1Log, lagMs: Int)?
        var profile: LensProfileKind = .computed
    }

    nonisolated func run(onSolve: (@Sendable (URL, ClosedRange<Int>) async -> Void)?) async -> Outcome {
        func fail(_ s: String) -> Outcome { Outcome(state: .failed(s)) }
        guard let header = MLVHeader.timing(of: mlv) else {
            return fail(String(localized: "Couldn't read the clip's timing", bundle: L10n.bundle))
        }
        let timing = squeezeFix.map(header.withSqueeze) ?? header
        let full = LogMatcher.candidates(for: timing, logs: logs, skew: nil)
        guard !full.isEmpty else { return Outcome(state: .noLog) }
        // With a learned clock offset, search near the expected position first; the full search is the fallback.
        // When it comes from the clips shot around this one, a match anywhere else must be strong: among hours of
        // logs, a weak one is a look-alike.
        let near = clock.map { LogMatcher.candidates(for: timing, logs: logs, skew: $0.skew) }
        let elsewhere = clock?.isLocal == true ? LogMatcher.minR2AwayFromNeighbours : 0
        var passes = [(near ?? [], elsewhere), (full, elsewhere)]
        if let clock, clock.isLocal {
            passes.insert((LogMatcher.candidates(for: timing, logs: logs, skew: clock.skew, window: LogMatcher.localWindowSeconds), 0), at: 0)
        }
        if Task.isCancelled { return Outcome(state: .pending) }

        var best: (log: A1Log, result: SyncResult)?
        var sawAmbiguous = false, sawMotion = false
        // Fast windows first. An uncertain result is never written: retry every candidate
        // with the full clip, using the same confidence and ambiguity thresholds.
        for runner in [motionRunner, fullMotionRunner].compactMap({ $0 }) {
            if Task.isCancelled { return Outcome(state: .pending) }
            let motion: [MotionSample]
            do { motion = try await runner(mlv) } catch {
                if Task.isCancelled || error is CancellationError { return Outcome(state: .pending) }
                return fail(String(localized: "Motion analysis failed: \(error.localizedDescription)", bundle: L10n.bundle))
            }
            sawAmbiguous = false; sawMotion = false
            for (pass, minR2) in passes where best == nil {
                for c in pass {
                    if Task.isCancelled { return Outcome(state: .pending) }
                    guard let log = try? await decodedLogs.log(c.log.url) else { continue }
                    await onSolve?(c.log.url, c.searchMs)
                    do {
                        let r = try solver(motion, timing.fps, log, c.searchMs)
                        guard r.r2 >= minR2 else { sawAmbiguous = true; continue }
                        if best.map({ r.r2 > $0.result.r2 }) ?? true { best = (log, r) }
                    } catch SyncRefusal.ambiguous {
                        sawAmbiguous = true
                    } catch SyncRefusal.noOverlap {
                    } catch {
                        sawMotion = true
                    }
                }
            }
            // The sampled engine already analyses short/high-fps clips in full.
            // Retrying identical complete evidence cannot improve a refused result.
            if best != nil || motion.count >= timing.frames - 1 { break }
        }
        guard let best else {
            return Outcome(state: sawAmbiguous ? .ambiguous : sawMotion ? .notEnoughMotion : .noLog)
        }

        let written = await write(timing: timing, logURL: best.log.url, offsetMs: Double(-best.result.lagMs))
        if let failure = written.failure { return failure }
        let light = A1Log(url: best.log.url, start: best.log.start, rateHz: best.log.rateHz, gyro: [])
        return Outcome(state: .synced(r2: best.result.r2, log: best.log.url.lastPathComponent, offsetMs: Double(-best.result.lagMs)),
                       skewEntry: (timing, light, best.result.lagMs), profile: written.profile)
    }

    /// After a refused sync: place the clip where the clock offset learned on synced clips puts it.
    /// Only a log covering the whole expected clip span is used; nil when none does.
    nonisolated func placeApproximately(skew: TimeInterval) async -> Outcome? {
        guard let header = MLVHeader.timing(of: mlv) else { return nil }
        let timing = squeezeFix.map(header.withSqueeze) ?? header
        guard let (log, lagMs) = LogMatcher.approximatePlacement(for: timing, logs: logs, skew: skew) else { return nil }
        let offsetMs = Double(-lagMs)
        let written = await write(timing: timing, logURL: log.url, offsetMs: offsetMs)
        if let failure = written.failure { return failure }
        return Outcome(state: .approximate(log: log.url.lastPathComponent, offsetMs: offsetMs), profile: written.profile)
    }

    private nonisolated func write(timing: ClipTiming, logURL: URL, offsetMs: Double) async -> (failure: Outcome?, profile: LensProfileKind) {
        func fail(_ s: String) -> (failure: Outcome?, profile: LensProfileKind) { (Outcome(state: .failed(s)), .computed) }
        let pending: (failure: Outcome?, profile: LensProfileKind) = (Outcome(state: .pending), .computed)
        let calibration: [String: Any]
        var profile = LensProfileKind.computed
        if let c = lens.calibratedProfiles.lazy.compactMap({ try? LensProfile.calibrated($0, for: timing) }).first {
            calibration = c
            profile = .calibrated
        } else {
            do { calibration = try LensProfile.computed(focalMM: lens.focalMM, lensName: lens.name, timing: timing) }
            catch { return fail(String(localized: "Couldn't build the lens profile: \(String(describing: error))", bundle: L10n.bundle)) }
        }
        let prepared: GyroLogExcerpt.Prepared
        do {
            let data = try GyroflowProject.make(clipDir: clipDir, timing: timing, log: logURL, offsetMs: offsetMs,
                                              calibration: calibration, position: position,
                                              videoDir: GyroflowFrameLinks.directory(destination: dest, clipDir: clipDir))
            prepared = try GyroLogExcerpt.prepare(data, destination: dest)
        } catch {
            if Task.isCancelled || error is CancellationError { return pending }
            return fail(String(localized: "Couldn't write the Gyroflow project: \(String(describing: error))", bundle: L10n.bundle))
        }
        if Task.isCancelled { return pending }
        // A file saved meanwhile (e.g. by Gyroflow) is only replaced on an explicit regeneration.
        if !force, FileManager.default.fileExists(atPath: dest.path) { return (Outcome(state: .existing), profile) }
        do { try backupIfNeeded() } catch {
            return fail(String(localized: "Couldn't back up the existing Gyroflow project: \(error.localizedDescription)", bundle: L10n.bundle))
        }
        if Task.isCancelled { return pending }
        do {
            try prepared.persistLog()
            try GyroflowFrameLinks.create(destination: dest, clipDir: clipDir, frames: timing.frames)
            try Task.checkCancellation()
            try GyroflowProject.write(prepared.projectData, to: dest)
        } catch {
            if Task.isCancelled || error is CancellationError { return pending }
            return fail(String(localized: "Couldn't write the Gyroflow project: \(error.localizedDescription)", bundle: L10n.bundle))
        }
        return (nil, profile)
    }


    /// Copies the file about to be replaced to `<backupDir>/<name>-<yyyyMMdd-HHmmss>.gyroflow`.
    private func backupIfNeeded() throws {
        try GyroflowProject.backup(dest, to: backupDir)
    }
}

/// Clock offset expected for a clip (A1 = camera + skew). `isLocal`: given by several clips shot around it.
struct ClockOffset: Sendable {
    let skew: TimeInterval
    let isLocal: Bool
}

/// A log found in a chosen folder: header-only `A1Log`, plus the file size and date it was read at.
struct LogIndexEntry: Sendable {
    let log: A1Log
    let size: Int
    let modified: Date?
}

/// Decoded logs, least recently used dropped beyond `capacity`.
actor DecodedLogCache {
    private let capacity: Int
    private let reader: @Sendable (URL) throws -> A1Log
    private var entries: [(path: String, log: A1Log)] = []

    init(capacity: Int, reader: @escaping @Sendable (URL) throws -> A1Log) {
        self.capacity = capacity; self.reader = reader
    }

    func log(_ url: URL) throws -> A1Log {
        if let i = entries.firstIndex(where: { $0.path == url.path }) {
            let e = entries.remove(at: i)
            entries.append(e)
            return e.log
        }
        let log = try reader(url)
        entries.append((url.path, log))
        if entries.count > capacity { entries.removeFirst(entries.count - capacity) }
        return log
    }
}
