// SPDX-License-Identifier: GPL-3.0-or-later
import Combine
import Foundation

/// UI-facing state: remembered folder, mounted shoots, dual ISO mode.
///
/// Shoots are identified by their standardized folder path. The saved list
/// (`mountedShoots`) holds what the user wants mounted: it survives quits,
/// engine crashes and disk unplugs, and is only shrunk by a deliberate unmount.
/// Methods never throw: failures become French `alert` strings.
@MainActor
public final class AppState: ObservableObject {
    enum Key {
        /// The last folder added. Kept for `LegacyMigration` and for going back to a version with a single folder.
        static let lastFolder = "lastFolder"
        /// Bookmarks of the listed folders, in order.
        static let folders = "folders"
        static let followsOpenProject = "mountsOpenProjectShoots"
        static let mountedShoots = "mountedShoots"
        static let dualISOMode = "dualISOMode"
        static let fixBadPixels = "fixBadPixels"
        static let fixFocusPixels = "fixFocusPixels"
    }

    /// The listed folders, in the order they were added. Those on an unplugged disk come back with it.
    @Published public private(set) var folders: [URL] = []
    @Published private var shootsByFolder: [String: [Shoot]] = [:]
    /// The shoots of every listed folder; one reached through two folders belongs to the first.
    public var shoots: [Shoot] { folders.flatMap(shoots(in:)) }
    /// Folder paths of the shoots currently mounted.
    @Published public private(set) var mounted: Set<String> = [] {
        didSet { updateDesqueezeTargets() }
    }
    /// Mounted anamorphic shoots (mount path + squeeze factor), for « Desqueeze in Resolve ».
    @Published public private(set) var desqueezeTargets: [ResolveDesqueeze.Target] = []
    /// A « Desqueeze in Resolve » run is in flight.
    @Published public private(set) var desqueezing = false
    @Published public private(set) var openingResolve = false
    @Published public private(set) var resolveProjectProgress: ResolveProject.Progress?
    private var projectProgressID: UUID?
    public typealias ProjectRunnerFactory = (@escaping @Sendable (String) -> Void) -> ResolveDesqueeze.Runner
    private let projectRunnerFactory: ProjectRunnerFactory?
    @Published public private(set) var waitingForResolveGyro = false
    /// Whether the last « Desqueeze in Resolve » of this session reached Resolve Studio (nil: not tried yet).
    public private(set) var resolveReachable: Bool?
    @Published public private(set) var mode: DualISOMode
    @Published public private(set) var alert: String?
    /// FUSE-T is missing or outdated: the app is not started yet (menu shows the alert icon
    /// and « Installer FUSE-T… »). Set by the app shell.
    @Published public var needsFuseT = false
    /// Folder keys with a mount/unmount from `toggle` in flight.
    @Published public private(set) var busy: Set<String> = []
    /// Shoots whose clips are being indexed before their mount, by folder key (total 0: nothing to index so far).
    @Published public private(set) var preparing: [String: ShootIndexer.Progress] = [:]
    private var preparations: [String: Task<Void, Never>] = [:]
    private let indexer: ShootIndexer.Run?
    /// Non-error hint (e.g. anamorphic pixel aspect), shown once per shoot per session.
    @Published public private(set) var info: String?
    /// Applied on the next mount.
    @Published public var fixBadPixels = true {
        didSet { defaults.set(fixBadPixels, forKey: Key.fixBadPixels) }
    }
    @Published public var fixFocusPixels = true {
        didSet { defaults.set(fixFocusPixels, forKey: Key.fixFocusPixels) }
    }

    @Published public var settingsPresented = false
    @Published public var settingsSection = "general"
    public let projects: ResolveProjectStore
    public let projectReceiptsURL: URL?
    @Published public var timelineSize: ResolveTimelineSize {
        didSet { defaults.set(timelineSize.rawValue, forKey: "resolveTimelineSize"); refreshProjectMenuScript() }
    }
    @Published public var colorManagement: ResolveColorManagement {
        didSet { defaults.set(colorManagement.rawValue, forKey: "resolveColorManagement"); refreshProjectMenuScript() }
    }
    public static let timelineFrameRates: [Double] = [16,18,23.976,24,25,29.97,30,47.952,48,50,59.94,60,72,90,95.904,96,100,119.88,120]
    @Published public var timelineFrameRate: Double? {
        didSet { defaults.set(timelineFrameRate, forKey: "resolveTimelineFrameRate"); refreshProjectMenuScript() }
    }
    /// Conform clips shot at 36/48 fps to the timeline cadence so they play as slow motion.
    @Published public var slowMotionHighFrameRates: Bool {
        didSet { defaults.set(slowMotionHighFrameRates, forKey: "resolveSlowMotionHighFrameRates"); refreshProjectMenuScript() }
    }
    @Published public var includeAllShots: Bool {
        didSet { defaults.set(includeAllShots, forKey: "resolveIncludeAllShots"); refreshProjectMenuScript() }
    }
    @Published public var projectName: String {
        didSet { defaults.set(projectName, forKey: "resolveProjectName"); refreshProjectMenuScript() }
    }
    public var resolvedProjectName: String {
        let name = projectName.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? "My Project" : name
    }
    @Published public var timelineName: String {
        didSet { defaults.set(timelineName, forKey: "resolveTimelineName"); refreshProjectMenuScript() }
    }
    public var resolvedTimelineName: String {
        let name = timelineName.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? "All shots" : name
    }
    public func showSettings(section: String = "general") {
        settingsSection = section; settingsPresented = true
    }
    public func previewSqueeze(clip: Clip, shoot: Shoot) async -> Int {
        guard let mlv = clip.files.first else { return 1 }
        let correction = resolveShoots[Self.key(shoot.folder)]?.corrections[SqueezeFix.relativeName(of: mlv, in: shoot.folder)]
        return await Task.detached { max(1, correction ?? MLVHeader.horizontalSqueeze(of: mlv) ?? 1) }.value
    }
    public func previewDirectory(clip: Clip, shoot: Shoot) async -> URL? {
        guard let mount = mountPoints[Self.key(shoot.folder)], mounted.contains(Self.key(shoot.folder)), let mlv = clip.files.first else { return nil }
        // The mount is listed once for all its clips.
        let k = Self.key(shoot.folder)
        let listing = mountListings[k] ?? Task.detached {
            (try? FileManager.default.contentsOfDirectory(atPath: mount.path)) ?? []
        }
        mountListings[k] = listing
        let names = await listing.value
        if let dir = GyroSyncCoordinator.clipDir(mountPoint: mount, mlv: mlv, names: names) { return dir }
        mountListings[k] = nil  // read too early or changed: list again next time
        return nil
    }

    private let manager: MountManager
    private let defaults: UserDefaults
    private let scan: (URL) throws -> [Shoot]
    private var eventTask: Task<Void, Never>?
    private var infoShown: Set<String> = []
    private var refreshHintShown = false
    /// Back-off before each automatic relaunch of a crashed engine.
    private let restartDelays: [Duration]
    /// A crash this long after the previous one starts a fresh retry budget.
    private let restartWindow: Duration
    /// Consecutive crashes per shoot key, with the time of the last one.
    private var crashes: [String: (count: Int, last: ContinuousClock.Instant)] = [:]
    private var restartTasks: [String: Task<Void, Never>] = [:]
    /// Per folder key: the header-correction notice last shown.
    private var fixNoticeShown: [String: String] = [:]
    /// Per folder key: squeeze factor of the last mount (nil = not anamorphic) and last mount point.
    private var squeezeFactors: [String: Int?] = [:]
    private var mountPoints: [String: URL] = [:]
    private let resolveRunner: ResolveDesqueeze.Runner?
    private let projectRunner: ResolveDesqueeze.Runner?
    private let projectProbeRunner: ResolveDesqueeze.Runner?
    private var resolveShoots: [String: (shoot: Shoot, corrections: [String: Int])] = [:]
    private var projectMenuTask: Task<Void, Never>?
    /// Listings of the mounted clips under way for the Resolve menu script, superseded ones included.
    private var menuScans: [UUID: Task<Void, Never>] = [:]
    private enum ProjectMenuAction { case create, open(ResolveProjectStore.Link), idle }
    private var projectMenuAction: ProjectMenuAction = .create
    /// Where the Resolve menu script is written (nil: never written, e.g. in tests).
    private let resolveScriptsDir: URL?
    private let prepareResolvePresets: (([Int]) -> ResolvePresets.Preparation)?
    private let prepareProjectPresets: (([ResolvePresets.Sizing]) -> ResolvePresets.Preparation)?
    /// Background gyro sync, told about every mount and unmount (nil: no gyro sync, e.g. in tests).
    public let gyro: GyroSyncCoordinator?

    public init(manager: MountManager, defaults: UserDefaults, scan: @escaping (URL) throws -> [Shoot],
                restartDelays: [Duration] = [.seconds(1), .seconds(5)],
                restartWindow: Duration = .seconds(60),
                resolveRunner: ResolveDesqueeze.Runner? = nil, resolveScriptsDir: URL? = nil,
                prepareResolvePresets: (([Int]) -> ResolvePresets.Preparation)? = nil,
                gyro: GyroSyncCoordinator? = nil,
                projectRunner: ResolveDesqueeze.Runner? = nil,
                projectRunnerFactory: ProjectRunnerFactory? = nil,
                projectProbeRunner: ResolveDesqueeze.Runner? = nil,
                prepareProjectPresets: (([ResolvePresets.Sizing]) -> ResolvePresets.Preparation)? = nil,
                projectReceiptsURL: URL? = nil,
                indexer: ShootIndexer.Run? = nil) {
        self.indexer = indexer
        self.projectReceiptsURL = projectReceiptsURL
        self.projects = ResolveProjectStore(defaults: defaults, receiptsURL: projectReceiptsURL)
        let savedFPS = defaults.double(forKey: "resolveTimelineFrameRate")
        self.timelineFrameRate = Self.timelineFrameRates.contains(savedFPS) ? savedFPS : nil
        self.colorManagement = ResolveColorManagement(rawValue: defaults.string(forKey: "resolveColorManagement") ?? "") ?? .conversionRec709A
        self.slowMotionHighFrameRates = defaults.object(forKey: "resolveSlowMotionHighFrameRates") == nil || defaults.bool(forKey: "resolveSlowMotionHighFrameRates")
        self.includeAllShots = defaults.object(forKey: "resolveIncludeAllShots") == nil || defaults.bool(forKey: "resolveIncludeAllShots")
        self.projectName = defaults.string(forKey: "resolveProjectName") ?? "My Project"
        self.timelineName = defaults.string(forKey: "resolveTimelineName") ?? "All shots"
        self.timelineSize = ResolveTimelineSize(rawValue: defaults.string(forKey: "resolveTimelineSize") ?? "") ?? .automatic
        self.manager = manager
        self.gyro = gyro
        self.resolveRunner = resolveRunner
        self.projectRunnerFactory = projectRunnerFactory
        self.projectRunner = projectRunner ?? resolveRunner
        self.projectProbeRunner = projectProbeRunner
        self.resolveScriptsDir = resolveScriptsDir
        self.prepareResolvePresets = prepareResolvePresets
        self.prepareProjectPresets = prepareProjectPresets
        self.defaults = defaults
        self.scan = scan
        self.restartDelays = restartDelays
        self.restartWindow = restartWindow
        mode = DualISOMode(rawValue: defaults.integer(forKey: Key.dualISOMode)) ?? .montageFluide
        if defaults.object(forKey: Key.fixBadPixels) != nil { fixBadPixels = defaults.bool(forKey: Key.fixBadPixels) }
        if defaults.object(forKey: Key.fixFocusPixels) != nil { fixFocusPixels = defaults.bool(forKey: Key.fixFocusPixels) }
        followsOpenProject = defaults.object(forKey: Key.followsOpenProject) == nil || defaults.bool(forKey: Key.followsOpenProject)
        migrateSingleFolder()
        resolveFolders()
        let stream = manager.events
        eventTask = Task { [weak self] in
            for await event in stream {
                guard let self else { return }
                self.handle(event)
            }
        }
    }

    deinit { eventTask?.cancel(); projectMenuTask?.cancel() }

    // MARK: Public API

    public func clearAlert() { alert = nil }
    public func clearInfo() { info = nil }

    /// Adds folders to the list and reads their shoots; one already listed is only read again.
    public func add(folders new: [URL]) async {
        for url in new {
            if !folders.contains(where: { Self.key($0) == Self.key(url) }) {
                guard let data = Self.bookmark(url) else {
                    alert = String(localized: "Couldn't read folder: \(url.path)", bundle: L10n.bundle)
                    continue
                }
                bookmarks.append(data)
                bookmarkOfFolder[Self.key(url)] = data
                folders.append(url)
                defaults.set(data, forKey: Key.lastFolder)
            }
            rescan(url)
        }
        await mountPendingProjectShoots()
    }

    /// Unmounts the folder's shoots and takes it off the list. A busy shoot keeps the folder listed.
    public func remove(folder: URL) async {
        let k = Self.key(folder)
        let others = Set(folders.filter { Self.key($0) != k }.flatMap { shootsByFolder[Self.key($0)] ?? [] }.map { Self.key($0.folder) })
        let own = (shootsByFolder[k] ?? []).filter { !others.contains(Self.key($0.folder)) }
        guard !own.contains(where: { isBusy($0) }) else { return }
        for shoot in own where mounted.contains(Self.key(shoot.folder)) { await toggle(shoot) }
        guard !own.contains(where: { mounted.contains(Self.key($0.folder)) }) else { return }
        for shoot in own { cancelRestart(Self.key(shoot.folder)); saved.removeAll { $0 == Self.key(shoot.folder) } }
        let known = bookmarkOfFolder.removeValue(forKey: k)  // does not resolve while its disk is away
        bookmarks.removeAll { $0 == known || Self.resolve($0).map { Self.key($0.url) == k } ?? false }
        folders.removeAll { Self.key($0) == k }
        shootsByFolder[k] = nil
    }

    /// The folder's shoots, without those already listed by a previous folder.
    public func shoots(in folder: URL) -> [Shoot] {
        var seen = Set<String>()
        for f in folders {
            let list = (shootsByFolder[Self.key(f)] ?? []).filter { seen.insert(Self.key($0.folder)).inserted }
            if Self.key(f) == Self.key(folder) { return list }
        }
        return []
    }

    /// Mounts every listed shoot that is not mounted yet.
    public func mountAll() async {
        for shoot in shoots where !mounted.contains(Self.key(shoot.folder)) { await toggle(shoot) }
    }

    public func toggle(_ shoot: Shoot) async {
        let k = Self.key(shoot.folder)
        guard !isBusy(shoot) else { return }
        busy.insert(k)
        defer { busy.remove(k) }
        cancelRestart(k)
        if mounted.contains(k) {
            let stopped = await stopMenuScans()
            do {
                try await manager.unmount(shoot)
                mounted.remove(k)
                saved.removeAll { $0 == k }
                gyro?.shootUnmounted(shoot)
            } catch {
                alert = Self.busyAlert([shoot.name])
            }
            if stopped { refreshProjectMenuScript() }
        } else {
            if await mount(shoot), !saved.contains(k) { saved.append(k) }
        }
    }

    /// Unmounts every mounted shoot, whatever folder it came from.
    public func unmountAll() async {
        cancelPreparations()
        var stopped = false
        defer { if stopped { refreshProjectMenuScript() } }
        // Pending relaunches of crashed engines are abandoned: the user wants everything off.
        for k in Array(restartTasks.keys) { cancelRestart(k); saved.removeAll { $0 == k } }
        var failed: [String] = []
        for shoot in await manager.mounted.keys {
            let k = Self.key(shoot.folder)
            // Each time: the previous unmount refreshed the menu script, which lists the shoots still mounted.
            if await stopMenuScans() { stopped = true }
            do {
                try await manager.unmount(shoot)
                mounted.remove(k)
                saved.removeAll { $0 == k }
                gyro?.shootUnmounted(shoot)
            } catch { failed.append(shoot.name) }
        }
        // Anything not known to the manager anymore is no longer mounted.
        let live = Set(await manager.mounted.keys.map { Self.key($0.folder) })
        for k in mounted where !live.contains(k) {
            mounted.remove(k); saved.removeAll { $0 == k }
            gyro?.shootUnmounted(folder: k)
        }
        if !failed.isEmpty { alert = Self.busyAlert(failed) }
    }

    public func setMode(_ m: DualISOMode) async {
        mode = m
        defaults.set(m.rawValue, forKey: Key.dualISOMode)
        let failed = await manager.setMode(m)
        if m == .qualiteEtalonnage, !refreshHintShown {
            refreshHintShown = true
            info = String(localized: "In Resolve, select the clips, then right-click → Refresh.", bundle: L10n.bundle)
        }
        if !failed.isEmpty {
            let names = failed.map(\.name).sorted().joined(separator: ", ")
            alert = String(localized: "Dual ISO mode couldn't be applied to: \(names).", bundle: L10n.bundle)
        }
    }

    /// The Wait choice keeps the UI live and opens Resolve as soon as pending/running jobs finish.
    public func waitForResolveGyro() async -> Bool {
        guard !waitingForResolveGyro else { return false }
        waitingForResolveGyro = true
        defer { waitingForResolveGyro = false }
        while gyro?.progress.isActive == true {
            do { try await Task.sleep(for: .milliseconds(200)) } catch { return false }
        }
        return !Task.isCancelled
    }

    /// Header cadence of every mounted clip, read off the UI thread to propose the timeline frame rate.
    public func mountedFrameRates() async -> [Double] {
        let files = mounted.sorted().compactMap { resolveShoots[$0]?.shoot }.flatMap { $0.clips.compactMap(\.files.first) }
        return await Task.detached { files.compactMap { MLVHeader.videoFormat(of: $0)?.fps } }.value
    }

    /// Rebuild a fresh mounted-media snapshot off the UI thread, including clips added since mounting.
    public func resolveProjectMedia(progressID: UUID? = nil, sources: Set<String>? = nil) async -> [ResolveProject.ShootMedia] {
        let snapshot = mounted.sorted().compactMap { k -> (String, Shoot, URL, [String: Int])? in
            guard let record = resolveShoots[k], let mount = mountPoints[k],
                  sources == nil || sources!.contains(record.shoot.folder.standardizedFileURL.path) else { return nil }
            return (k, record.shoot, mount, record.corrections)
        }
        let emit: @Sendable (ResolveProject.Progress) -> Void = { [weak self] progress in
            guard let progressID else { return }
            Task { @MainActor [weak self] in self?.publishProjectProgress(progress, id: progressID) }
        }
        let work = Task.detached {
            let refreshed = snapshot.enumerated().map { index, entry in
                let (key, shoot, mount, corrections) = entry
                emit(.init(fraction: 0.05 * Double(index) / Double(max(1, snapshot.count)),
                           task: ResolveProject.text("Listing source folder: ", "Inventaire du dossier source : ") + shoot.name))
                let fresh = (try? ShootScanner.scan(shoot.folder))?.first { $0.folder.standardizedFileURL == shoot.folder.standardizedFileURL } ?? shoot
                return (key, fresh, mount, corrections)
            }
            let total = refreshed.reduce(0) { $0 + $1.1.clips.count }
            var completed = 0
            return refreshed.map { key, shoot, mount, corrections in
                let offset = completed
                let media = ResolveProject.discover(shoot, mount: mount, corrections: corrections) { done, _, name in
                    let count = offset + done
                    emit(.init(fraction: 0.05 + 0.55 * Double(count) / Double(max(1, total)),
                               task: ResolveProject.text("Scanning mounted clips", "Analyse des plans montés") + " \(count)/\(total) — " + name))
                }
                completed += shoot.clips.count
                return (key, media)
            }
        }
        let scanID = UUID()
        if progressID == nil { menuScans[scanID] = Task { _ = await work.value } }
        let result = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
        menuScans[scanID] = nil
        if let progressID {
            publishProjectProgress(.init(fraction: 0.6, task: ResolveProject.text("Preparing Resolve scripts and presets…", "Préparation des scripts et préréglages Resolve…")), id: progressID)
        }
        return result.filter { mounted.contains($0.0) }.map { $0.1 }
    }

    private func publishProjectProgress(_ progress: ResolveProject.Progress, id: UUID) {
        guard projectProgressID == id,
              progress.fraction >= (resolveProjectProgress?.fraction ?? 0) else { return }
        resolveProjectProgress = progress
    }

    /// Launch is supplied by the AppKit shell; all filesystem and Resolve work remains asynchronous.
    public func openResolveProjects(launch: () async throws -> Void,
                                    confirmSwitch: (String, String) async -> Bool,
                                    createOnly: Bool = false, frameRate: Double? = nil) async -> (text: String, isError: Bool)? {
        guard !openingResolve && !desqueezing else { return nil }
        // Stop before Resolve: a missing third-party LUT would leave a half-prepared project.
        guard colorManagement.isLUTInstalled() else {
            return (ResolveProject.text("The Kubik LUTs are not installed. Download them for free from ", "Les LUT Kubik ne sont pas installées. Téléchargez-les gratuitement sur ")
                    + ResolveColorManagement.kubikURL.absoluteString
                    + ResolveProject.text(", install them in DaVinci Resolve, then try again. Or choose another color management in Settings.", ", installez-les dans DaVinci Resolve, puis réessayez. Ou choisissez une autre gestion des couleurs dans les Réglages."), true)
        }
        let frameRate = frameRate ?? timelineFrameRate
        projectMenuAction = .create
        projectMenuTask?.cancel()
        openingResolve = true
        let progressID = UUID()
        projectProgressID = progressID
        resolveProjectProgress = .init(fraction: 0, task: ResolveProject.text("Scanning mounted clips…", "Analyse des plans montés…"))
        defer { openingResolve = false; projectProgressID = nil; resolveProjectProgress = nil }
        let discovered = await resolveProjectMedia(progressID: progressID)
        let media = ResolveProject.combined(discovered, name: resolvedProjectName)
        let factors = Set(media.flatMap(\.media).map(\.factor).filter { $0 > 1 }).sorted()
        let presets = ResolveProject.sizingPresets(shoots: media, timelineSize: timelineSize)
        let preparation = prepareProjectPresets?(presets) ?? prepareResolvePresets?(factors)
        projectMenuTask?.cancel()
        do {
            if let dir = resolveScriptsDir { try ResolveProject.installMenuScript(shoots: media, in: dir, timelineSize: timelineSize, createOnly: createOnly, receiptsURL: projectReceiptsURL, includeAllShots: includeAllShots, timelineName: resolvedTimelineName, frameRate: frameRate, colorManagement: colorManagement, slowMotion: slowMotionHighFrameRates) }
            try await launch()
        } catch { return (error.localizedDescription, true) }
        guard !media.isEmpty, media.contains(where: { !$0.media.isEmpty }) else {
            let names = media.flatMap(\.warnings).joined(separator: ", ")
            return (ResolveProject.text("No mounted DNG sequences were found. Mount a shoot, then try again.", "Aucune séquence DNG montée trouvée. Montez un tournage, puis réessayez.") + (names.isEmpty ? "" : "\n" + names), !media.isEmpty)
        }
        resolveProjectProgress = .init(fraction: 0.65, task: ResolveProject.text("Waiting for Resolve…", "Connexion à Resolve…"))
        let runner = projectRunnerFactory? { [weak self] line in
            guard let progress = ResolveProject.Progress.parse(line) else { return }
            Task { @MainActor [weak self] in
                self?.publishProjectProgress(.init(fraction: 0.7 + 0.3 * progress.fraction, task: progress.task), id: progressID)
            }
        } ?? projectRunner
        guard let projectRunner = runner else { return (ResolveProject.guide, false) }
        if let probe = projectProbeRunner, !(await ResolveProject.waitForConnection(runner: probe)) {
            return ResolveProject.message(.unavailable)
        }
        let outcome = await ResolveProject.execute(shoots: media, runner: projectRunner, confirmSwitch: confirmSwitch,
                                                   connectionAttempts: projectProbeRunner == nil ? 30 : 1,
                                                   timelineSize: timelineSize, createOnly: createOnly, onReceipt: { self.projects.ingest($0) }, includeAllShots: includeAllShots, timelineName: resolvedTimelineName, frameRate: frameRate, colorManagement: colorManagement, slowMotion: slowMotionHighFrameRates)
        var result = ResolveProject.message(outcome)
        if case .report = outcome {
            if !defaults.bool(forKey: "resolveProjectGuideShown") {
                if !result.text.contains(ResolveProject.guide) { result.text += "\n\n" + ResolveProject.guide }
                defaults.set(true, forKey: "resolveProjectGuideShown")
            }
            if preparation == .manual && !includeAllShots { result.text += "\n\n" + ResolvePresets.manualMessage() + "\n" + presets.map(\.manualStep).joined(separator: "\n") }
        }
        return result
    }

    public func openLinkedProject(_ link: ResolveProjectStore.Link, launch: () async throws -> Void,
                                  confirmSwitch: (String, String) async -> Bool,
                                  confirmAddClips: (Int, String) async -> ResolveProject.NewClipsChoice = { _,_ in .skip }) async -> (text: String, isError: Bool)? {
        guard !openingResolve, !desqueezing, !waitingForResolveGyro else { return nil }
        projectMenuAction = .open(link)
        projectMenuTask?.cancel()
        openingResolve = true
        let progressID = UUID()
        projectProgressID = progressID
        resolveProjectProgress = .init(fraction: 0, task: ResolveProject.text("Scanning mounted clips…", "Analyse des plans montés…"))
        defer { openingResolve = false; projectProgressID = nil; resolveProjectProgress = nil }
        let media = await linkedProjectMedia(link, progressID: progressID)
        let preparation = prepareProjectPresets?(ResolveProject.sizingPresets(shoots: media))
            ?? prepareResolvePresets?(Set(media.flatMap(\.media).map(\.factor).filter { $0 > 1 }).sorted())
        do {
            if let dir = resolveScriptsDir {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                try ResolveProject.openScript(link: link, menu: true, shoots: media, slowMotion: slowMotionHighFrameRates).write(to: dir.appendingPathComponent(ResolveProject.menuScriptName), atomically: true, encoding: .utf8)
            }
            try await launch()
        } catch { return (error.localizedDescription, true) }
        resolveProjectProgress = .init(fraction: 0.65, task: ResolveProject.text("Waiting for Resolve…", "Connexion à Resolve…"))
        let runner = projectRunnerFactory? { [weak self] line in
            guard let progress = ResolveProject.Progress.parse(line) else { return }
            Task { @MainActor [weak self] in
                self?.publishProjectProgress(.init(fraction: 0.7 + 0.3 * progress.fraction, task: progress.task), id: progressID)
            }
        } ?? projectRunner
        guard let projectRunner = runner else { return (ResolveProject.guide, false) }
        if let probe = projectProbeRunner, !(await ResolveProject.waitForConnection(runner: probe)) { return ResolveProject.message(.unavailable) }
        var result = await ResolveProject.open(link: link, runner: projectRunner, confirmSwitch: confirmSwitch,
                                              shoots: media, confirmAddClips: confirmAddClips, slowMotion: slowMotionHighFrameRates)
        if preparation == .manual { result.text += "\n\n" + ResolvePresets.manualMessage() }
        return result
    }

    private func linkedProjectMedia(_ link: ResolveProjectStore.Link, progressID: UUID? = nil) async -> [ResolveProject.ShootMedia] {
        let sources = Set(projects.links.filter {
            $0.name == link.name && $0.database == link.database && $0.folder == link.folder
        }.map(\.source) + [link.source])
        return await resolveProjectMedia(progressID: progressID, sources: sources)
    }

    public func clearResolveProjectLinks() {
        projectMenuAction = .idle
        projectMenuTask?.cancel()
        projects.clear()
        refreshProjectMenuScript()
    }

    public func removeResolveProjectLink(_ link: ResolveProjectStore.Link) {
        if case .open(let selected) = projectMenuAction, selected.id == link.id { projectMenuAction = .idle }
        projects.remove(link)
        refreshProjectMenuScript()
    }

    /// Names of the mounted shoots, to propose the Resolve project that matches them.
    public var mountedShootNames: [String] { mounted.sorted().compactMap { resolveShoots[$0]?.shoot.name } }

    /// Lists the projects of Resolve's current library, launching Resolve first if needed. nil while busy.
    public func listResolveProjects(launch: () async throws -> Void) async -> ResolveProjectList.Outcome? {
        guard !openingResolve, !desqueezing, !waitingForResolveGyro else { return nil }
        openingResolve = true
        let progressID = UUID()
        projectProgressID = progressID
        resolveProjectProgress = .init(fraction: 0.2, task: ResolveProject.text("Waiting for Resolve…", "Connexion à Resolve…"))
        defer { openingResolve = false; projectProgressID = nil; resolveProjectProgress = nil }
        do { try await launch() } catch { return .failed(error.localizedDescription) }
        guard let runner = projectRunner else { return .failed(ResolveProject.guide) }
        if let probe = projectProbeRunner, !(await ResolveProject.waitForConnection(runner: probe)) { return .unavailable }
        publishProjectProgress(.init(fraction: 0.7, task: ResolveProject.text("Listing Resolve projects…", "Liste des projets Resolve…")), id: progressID)
        return await ResolveProjectList.list(runner: runner)
    }

    /// Links an existing Resolve project to every mounted shoot, replacing their current links (the projects
    /// themselves are not changed). Returns the link to open, nil when nothing is mounted.
    @discardableResult
    public func linkResolveProject(_ project: ResolveProjectList.Project) -> ResolveProjectStore.Link? {
        let sources = mounted.sorted().compactMap { resolveShoots[$0]?.shoot.folder.standardizedFileURL.path }
        let links = sources.map {
            ResolveProjectStore.Link(source: $0, name: project.name, database: project.database, folder: project.folder)
        }
        links.forEach(projects.record)
        if !links.isEmpty { refreshProjectMenuScript() }
        return links.first
    }

    /// Stops listing the mounted clips: a clip folder being read keeps its volume from unmounting.
    /// True when a listing was stopped (the menu script is then to be refreshed after the unmount).
    private func stopMenuScans() async -> Bool {
        let menu = projectMenuTask, scans = Array(menuScans.values)
        projectMenuTask = nil
        menu?.cancel()
        await menu?.value  // it may not have started listing yet
        for scan in scans { await scan.value }
        return menu != nil || !scans.isEmpty
    }

    private func refreshProjectMenuScript() {
        guard let dir = resolveScriptsDir else { return }
        projectMenuTask?.cancel()
        switch projectMenuAction {
        case .open(let link):
            projectMenuTask = Task { [weak self] in
                guard let self else { return }
                let media = await self.linkedProjectMedia(link)
                guard !Task.isCancelled, case .open(let selected) = self.projectMenuAction, selected == link else { return }
                do {
                    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                    try ResolveProject.openScript(link: link, menu: true, shoots: media, slowMotion: self.slowMotionHighFrameRates).write(to: dir.appendingPathComponent(ResolveProject.menuScriptName), atomically: true, encoding: .utf8)
                } catch { self.alert = error.localizedDescription }
            }
            return
        case .idle:
            try? "print('Choose an action in mlv2Resolve first.')".write(to: dir.appendingPathComponent(ResolveProject.menuScriptName), atomically: true, encoding: .utf8)
            return
        case .create: break
        }
        projectMenuTask = Task { [weak self] in
            guard let self else { return }
            let discovered = await self.resolveProjectMedia()
            let media = ResolveProject.combined(discovered, name: self.resolvedProjectName)
            guard !Task.isCancelled, case .create = self.projectMenuAction else { return }
            do { try ResolveProject.installMenuScript(shoots: media, in: dir, timelineSize: self.timelineSize, createOnly: true, receiptsURL: self.projectReceiptsURL, includeAllShots: self.includeAllShots, timelineName: self.resolvedTimelineName, frameRate: self.timelineFrameRate, colorManagement: self.colorManagement, slowMotion: self.slowMotionHighFrameRates) }
            catch { self.alert = error.localizedDescription }
        }
    }

    /// « Desqueeze in Resolve »: applies the « mlv2Resolve 1x<N> » Input Sizing preset to the clips of the mounted
    /// anamorphic shoots in Resolve's open project. Returns the alert text; nil if a run is already in flight.
    public func desqueezeInResolve() async -> (text: String, isError: Bool)? {
        guard !desqueezing && !openingResolve && !waitingForResolveGyro else { return nil }
        desqueezing = true
        defer { desqueezing = false }
        let targets = desqueezeTargets
        let factors = Array(Set(targets.map(\.factor))).sorted()
        let preparation = prepareResolvePresets?(factors)
        if preparation == .created {
            return (ResolvePresets.createdMessage(), false)
        }
        if preparation == .manual && !ResolvePresets.isResolveRunning() && !factors.isEmpty {
            return (ResolvePresets.manualMessage() + "\n\n" + factors.map {
                ResolveDesqueeze.missingStepText(factor: "\($0)", preset: ResolveDesqueeze.presetName($0))
            }.joined(separator: "\n\n"), true)
        }
        let outcome: ResolveDesqueeze.Outcome
        if let resolveRunner {
            outcome = await ResolveDesqueeze.run(targets: targets, runner: resolveRunner)
        } else {
            outcome = .notInstalled
        }
        resolveReachable = outcome.reachedResolve
        let message = ResolveDesqueeze.message(for: outcome, targets: targets)
        if case .failed = outcome { return message }
        if case .report(let report) = outcome, !report.missingPreset.isEmpty {
            return (ResolvePresets.manualMessage() + "\n\n" + message.text, message.isError)
        }
        if preparation == .manual && message.isError && !factors.isEmpty {
            let steps = factors.map {
                ResolveDesqueeze.missingStepText(factor: "\($0)", preset: ResolveDesqueeze.presetName($0))
            }.joined(separator: "\n\n")
            return (message.text + "\n\n" + ResolvePresets.manualMessage() + "\n\n" + steps, true)
        }
        return message
    }

    /// Launch: clears stale mounts, rescans the last folder, then remounts
    /// saved shoots whose folder still exists (missing ones are skipped
    /// silently and kept for a later replug).
    public func restore() async {
        try? await manager.cleanStaleMounts()
        resolveFolders()
        for f in folders { rescan(f) }
        await remount(saved)
    }

    public func volumeDidMount(_ volume: URL) async {
        let prefix = Self.prefix(volume)
        resolveFolders()
        for f in folders where Self.prefix(f).hasPrefix(prefix) { rescan(f) }
        await remount(saved.filter { $0.hasPrefix(prefix) })
        await mountPendingProjectShoots()
        if alert == Self.unplugAlert(volume) { alert = nil }
    }

    public func volumeWillUnmount(_ volume: URL) async {
        let prefix = Self.prefix(volume)
        for k in Array(restartTasks.keys) where k.hasPrefix(prefix) { cancelRestart(k) }
        cancelPreparations(under: prefix) // its open files would keep the disk from ejecting
        let affected = mounted.filter { $0.hasPrefix(prefix) }
        guard !affected.isEmpty else { return }
        // Drop them first so exit events during the unplug are not reported as crashes.
        mounted.subtract(affected)
        alert = Self.unplugAlert(volume)
        let live = await manager.mounted.keys
        for shoot in live where affected.contains(Self.key(shoot.folder)) {
            try? await manager.unmount(shoot, force: true) // the disk is going away
        }
        // Anything that refused to unmount is still mounted (its gyro sync keeps going).
        let still = Set(await manager.mounted.keys.map { Self.key($0.folder) })
        mounted.formUnion(affected.intersection(still))
        for k in affected where !still.contains(k) { gyro?.shootUnmounted(folder: k) }
    }

    // MARK: Open Resolve project

    /// Mounts the shoots of the project open in Resolve. Nothing is ever unmounted.
    @Published public var followsOpenProject = true {
        didSet {
            defaults.set(followsOpenProject, forKey: Key.followsOpenProject)
            if !followsOpenProject { followedProject = nil; pendingProjectMounts = [] }
        }
    }

    /// One check. Acts only when another project is open than at the previous check, so a shoot unmounted by
    /// hand stays unmounted. `runner` is nil while Resolve is closed.
    public func followOpenProject(mountRoot: URL, runner: ResolveDesqueeze.Runner?) async {
        guard followsOpenProject else { return }
        guard let runner else { followedProject = nil; pendingProjectMounts = []; relinkChecked = []; return }
        guard !followingProject, !openingResolve, !desqueezing, !waitingForResolveGyro else { return }
        followingProject = true
        defer { followingProject = false }
        guard let output = try? await runner(ResolveOpenProject.script(mountRoot: mountRoot, known: followedProject)),
              followsOpenProject, case let .open(project, mounts) = ResolveOpenProject.parse(output) else { return }
        if let mounts { await follow(project, mounts: mounts) }
        await relinkOfflineMedia(of: project, runner: runner)
    }

    /// Resolve keeps offline what it loaded before the mount: relinks, once per mount, the open project's offline media.
    private func relinkOfflineMedia(of project: ResolveOpenProject.Identity, runner: ResolveDesqueeze.Runner) async {
        relinkChecked.formIntersection(mounted)
        let new = mounted.subtracting(relinkChecked), roots = new.compactMap { mountPoints[$0] }.sorted { $0.path < $1.path }
        guard !roots.isEmpty, let output = try? await runner(ResolveOpenProject.relinkScript(mounts: roots, project: project)) else { return }
        let result = ResolveOpenProject.parseRelink(output)
        if result == .busy { return }
        relinkChecked.formUnion(new)
        if case let .done(_, offline) = result, offline > 0 {
            let notice = String(localized: "\(offline) media of the project “\(project.name)” are still offline in Resolve. Save the project, close it, then open it again.", bundle: L10n.bundle)
            info = info.map { $0 + "\n\n" + notice } ?? notice
        }
    }

    private func follow(_ project: ResolveOpenProject.Identity, mounts: [ResolveOpenProject.Mount]) async {
        followedProject = project
        relinkChecked = []
        projects.reloadReceipts()
        // The linked shoots first, whatever folder they are in; the media then tell the others, and find a
        // shoot moved to another disk by the name of its mount.
        for link in projects.links where link.name == project.name && link.database == project.database {
            let k = Self.key(URL(fileURLWithPath: link.source, isDirectory: true))
            guard !mounted.contains(k), FileManager.default.fileExists(atPath: k), let shoot = shoot(at: k) else { continue }
            await toggle(shoot)
        }
        pendingProjectMounts = mounts
        await mountPendingProjectShoots()
        if !pendingProjectMounts.isEmpty {
            let list = pendingProjectMounts.map { String(localized: "“\($0.name)”", bundle: L10n.bundle) }.joined(separator: ", ")
            let notice = String(localized: "The project “\(project.name)” uses \(list), not found in your folders. Plug in the disk or add the folder: it will be mounted automatically.", bundle: L10n.bundle)
            info = info.map { $0 + "\n\n" + notice } ?? notice
        }
    }

    /// Gives the shoot the project link of a folder of the same name that no longer exists, when `accept` confirms
    /// it is the same shoot. Several candidates with different projects are left alone.
    private func moveLink(to shoot: Shoot, where accept: (ResolveProjectStore.Link) -> Bool) {
        let found = projects.links.filter {
            ($0.source as NSString).lastPathComponent == shoot.folder.lastPathComponent
                && !FileManager.default.fileExists(atPath: $0.source) && accept($0)
        }
        guard let link = found.first,
              found.allSatisfy({ $0.name == link.name && $0.database == link.database }) else { return }
        projects.move(link, to: Self.key(shoot.folder))
    }

    /// Mounts the shoots the open project still needs, as far as they are listed. Called again when a disk or a
    /// folder is added. A name shared by several shoots is left to the user.
    private func mountPendingProjectShoots() async {
        func fold(_ s: String) -> String { s.precomposedStringWithCanonicalMapping.lowercased() }
        // Plain names first: a second shoot of the same name gets the disk name as a suffix.
        for need in pendingProjectMounts.sorted(by: { ($0.name.count, $0.name) < ($1.name.count, $1.name) }) {
            let name = need.name
            let inUse = Set(mounted.compactMap { mountPoints[$0].map { fold($0.lastPathComponent) } })
            if !inUse.contains(fold(name)) {
                let matches = shoots.filter {
                    guard !mounted.contains(Self.key($0.folder)), need.matches($0) else { return false }
                    let plain = MountPaths.sanitize($0.name)
                    let suffixed = "\(plain) (\(MountPaths.sanitize($0.volumeName, fallback: "disque")))"
                    return fold(name) == fold(plain) || (inUse.contains(fold(plain)) && fold(name) == fold(suffixed))
                }
                guard matches.count == 1, let shoot = matches.first else { continue }
                await toggle(shoot)
                guard mounted.contains(Self.key(shoot.folder)) else { continue }
            }
            if let k = mounted.first(where: { mountPoints[$0].map { fold($0.lastPathComponent) } == fold(name) }),
               let shoot = resolveShoots[k]?.shoot, need.matches(shoot), let project = followedProject {
                moveLink(to: shoot) { $0.name == project.name && $0.database == project.database }
            }
            pendingProjectMounts.removeAll { $0.name == name }
        }
    }

    private var followedProject: ResolveOpenProject.Identity?
    private var pendingProjectMounts: [ResolveOpenProject.Mount] = []
    private var followingProject = false
    /// Mounted shoots whose offline media were already relinked in the followed project.
    private var relinkChecked: Set<String> = []
    private var mountListings: [String: Task<[String], Never>] = [:]
    private var bookmarkOfFolder: [String: Data] = [:]

    // MARK: Private

    private var saved: [String] {
        get { defaults.stringArray(forKey: Key.mountedShoots) ?? [] }
        set { defaults.set(newValue, forKey: Key.mountedShoots) }
    }

    /// `standardizedFileURL` drops a leading `/private` only while the path
    /// exists, so strip it explicitly: the key must not change when a folder
    /// disappears (unplugged disk, deleted folder).
    nonisolated static func key(_ url: URL) -> String {
        var p = url.standardizedFileURL.path
        for d in ["/var/", "/tmp/", "/etc/"] where p.hasPrefix("/private" + d) { p.removeFirst("/private".count) }
        return p
    }
    nonisolated static func prefix(_ volume: URL) -> String {
        let p = key(volume)
        return p.hasSuffix("/") ? p : p + "/"
    }
    /// User-initiated unmounts are never forced: a busy volume stays mounted.
    static func busyAlert(_ names: [String]) -> String {
        let list = names.sorted().map { String(localized: "“\($0)”", bundle: L10n.bundle) }.joined(separator: ", ")
        return String(localized: "Couldn't unmount \(list): files may be open in Resolve.", bundle: L10n.bundle)
    }

    static func unplugAlert(_ volume: URL) -> String {
        String(localized: "Disk “\(volume.standardizedFileURL.lastPathComponent)” was unplugged", bundle: L10n.bundle)
    }

    private var bookmarks: [Data] {
        get { defaults.array(forKey: Key.folders) as? [Data] ?? [] }
        set { defaults.set(newValue, forKey: Key.folders) }
    }

    private static func bookmark(_ url: URL) -> Data? {
        try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
    }

    private static func resolve(_ bookmark: Data) -> (url: URL, stale: Bool)? {
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: bookmark, options: [.withoutUI, .withoutMounting],
                                 relativeTo: nil, bookmarkDataIsStale: &stale) else { return nil }
        return (url, stale)
    }

    /// First launch with several folders: the single folder of earlier versions, then the shoots still mounted
    /// from folders chosen before it, which that list no longer showed.
    private func migrateSingleFolder() {
        guard defaults.object(forKey: Key.folders) == nil else { return }
        var list: [Data] = []
        var root: String?
        if let last = defaults.data(forKey: Key.lastFolder) {
            list.append(last)
            root = Self.resolve(last).map { Self.key($0.url) }
        }
        for path in saved where path != root && !(root.map { path.hasPrefix($0 + "/") } ?? false) {
            let url = URL(fileURLWithPath: path, isDirectory: true)
            guard (try? scan(url))?.contains(where: { Self.key($0.folder) == path }) == true,
                  let data = Self.bookmark(url) else { continue }  // gone, or no clips anymore
            list.append(data)
        }
        if !list.isEmpty { bookmarks = list }
    }

    /// Lists the folders whose bookmark resolves. The others are kept: their disk may just be unplugged.
    private func resolveFolders() {
        var known = Dictionary(folders.map { (Self.key($0), $0) }, uniquingKeysWith: { a, _ in a })
        var list: [URL] = []
        let stored = bookmarks
        let fresh = stored.map { data -> Data in
            guard let (url, stale) = Self.resolve(data) else { return data }
            if !list.contains(where: { Self.key($0) == Self.key(url) }) { list.append(known.removeValue(forKey: Self.key(url)) ?? url) }
            let current = stale ? Self.bookmark(url) ?? data : data
            bookmarkOfFolder[Self.key(url)] = current
            return current
        }
        if fresh != stored { bookmarks = fresh }
        // A folder listed in this session stays while its disk is away.
        for f in folders where known[Self.key(f)] != nil { list.append(f) }
        if list != folders { folders = list }
    }

    private func rescan(_ folder: URL) {
        do {
            shootsByFolder[Self.key(folder)] = try scan(folder)
        } catch {
            shootsByFolder[Self.key(folder)] = []
            alert = String(localized: "Couldn't read folder: \(folder.path)", bundle: L10n.bundle)
        }
    }

    private func remount(_ paths: [String]) async {
        for path in paths where !mounted.contains(path) {
            guard FileManager.default.fileExists(atPath: path), let shoot = shoot(at: path) else { continue }
            await mount(shoot)
        }
    }

    /// The shoot for a saved folder path: from the current list, else by
    /// scanning the folder itself.
    private func shoot(at path: String) -> Shoot? {
        if let s = shoots.first(where: { Self.key($0.folder) == path }) { return s }
        let url = URL(fileURLWithPath: path, isDirectory: true)
        return (try? scan(url))?.first { Self.key($0.folder) == path }
    }

    /// A mount, an unmount or the preparation of a mount is in flight.
    public func isBusy(_ shoot: Shoot) -> Bool {
        let k = Self.key(shoot.folder)
        return busy.contains(k) || preparing[k] != nil
    }

    /// Indexes the clips the engine does not know yet. False: do not mount (stopped, or already in progress).
    private func prepareIndex(of shoot: Shoot) async -> Bool {
        guard let indexer else { return true }
        let k = Self.key(shoot.folder)
        guard preparing[k] == nil else { return false }
        preparing[k] = .init(done: 0, total: 0)
        let task = Task {
            await indexer(shoot) { [weak self] step in
                Task { @MainActor in if self?.preparing[k] != nil { self?.preparing[k] = step } }
            }
        }
        preparations[k] = task
        await task.value
        preparations[k] = nil
        preparing[k] = nil
        return !task.isCancelled
    }

    /// Stops the preparations under way; their shoots are not mounted.
    public func cancelPreparations(under prefix: String = "") {
        for (k, task) in preparations where k.hasPrefix(prefix) { task.cancel() }
    }

    @discardableResult
    private func mount(_ shoot: Shoot) async -> Bool {
        do {
            // Headers read once per mount, off the main actor; the engine, the info line, the Resolve
            // factor and the gyro sync all use this one result.
            guard await prepareIndex(of: shoot) else { return false }
            let analysis = await SqueezeFix.analyzeDetached(shoot)
            let url = try await manager.mount(shoot, mode: mode, fixBadPixels: fixBadPixels,
                                              fixFocusPixels: fixFocusPixels, samplingFixes: analysis.fixes)
            noteMountPoint(shoot, url, analysis)
            mounted.insert(Self.key(shoot.folder))
            startGyro(shoot, mountPoint: url, analysis)
            noteSqueeze(shoot)
            noteSqueezeFixes(shoot, analysis)
            noteCollision(shoot, mountedAt: url)
            // Moved to another disk: its Resolve project follows (the media paths in Resolve are the same).
            if let gyro { moveLink(to: shoot) { gyro.hasResults(for: shoot, in: $0.source) } }
            return true
        } catch {
            alert = String(localized: "Couldn't mount “\(shoot.name)”: \(Self.reason(error)).", bundle: L10n.bundle)
            return false
        }
    }

    /// The mount point got the disk-name suffix because another mounted shoot
    /// already uses the plain name.
    private func noteCollision(_ shoot: Shoot, mountedAt url: URL) {
        let plain = MountPaths.sanitize(shoot.name)
        let actual = url.lastPathComponent
        guard actual.precomposedStringWithCanonicalMapping != plain else { return }
        let notice = String(localized: "Two shoots are named “\(shoot.name)”: the second is mounted as “\(actual)”.", bundle: L10n.bundle)
        info = info.map { $0 + "\n\n" + notice } ?? notice
    }

    private func noteSqueeze(_ shoot: Shoot) {
        let k = Self.key(shoot.folder)
        guard !infoShown.contains(k), let n = squeezeFactors[k] ?? nil else { return }
        infoShown.insert(k)
        var hint = String(localized: "Anamorphic shoot 1x\(n): in Resolve, go to the Color page → Sizing → Input Sizing and set Width to \(n).", bundle: L10n.bundle)
        // The manual advice stays (free version); Studio users who already got through get the shortcut too.
        if resolveReachable == true { hint += " " + ResolveDesqueeze.hintSuffix() }
        info = hint
    }

    /// The clips whose header disagrees with the shoot majority were corrected (the engine serves them with
    /// the majority's sampling, see `SqueezeFix`). Told once per shoot, again only if the corrections change.
    private func noteSqueezeFixes(_ shoot: Shoot, _ analysis: SqueezeFix.Analysis) {
        let k = Self.key(shoot.folder)
        guard let notice = SqueezeFix.message(analysis.fixes), fixNoticeShown[k] != notice else { return }
        fixNoticeShown[k] = notice
        info = info.map { $0 + "\n\n" + notice } ?? notice
    }

    /// Starts the gyro sync of a freshly mounted shoot in the background. Logs are searched in the chosen
    /// folder when the shoot lies in it, else in the shoot's own folder.
    private func startGyro(_ shoot: Shoot, mountPoint: URL, _ analysis: SqueezeFix.Analysis) {
        guard let gyro else { return }
        // The widest one when several listed folders contain it: the logs may sit next to the shoot.
        let chosen = folders.filter { Self.prefix(shoot.folder).hasPrefix(Self.prefix($0)) }
            .min { Self.key($0).count < Self.key($1).count } ?? shoot.folder
        let k = Self.key(shoot.folder)
        Task { [weak self] in
            guard self?.mounted.contains(k) == true else { return }  // unmounted before this task started
            await gyro.shootMounted(shoot, mountPoint: mountPoint, chosenFolder: chosen,
                                    squeezeFixes: analysis.squeezeByName)
        }
    }

    /// Records the mount point and this mount's squeeze factor (majority of the clips, headers corrected).
    private func noteMountPoint(_ shoot: Shoot, _ url: URL, _ analysis: SqueezeFix.Analysis) {
        let k = Self.key(shoot.folder)
        squeezeFactors[k] = .some(analysis.squeeze)
        mountPoints[k] = url
        mountListings[k] = nil
        resolveShoots[k] = (shoot, analysis.squeezeByName)
    }

    private func updateDesqueezeTargets() {
        refreshProjectMenuScript()
        let targets = mounted.compactMap { k -> ResolveDesqueeze.Target? in
            guard let url = mountPoints[k], let f = squeezeFactors[k] ?? nil else { return nil }
            return ResolveDesqueeze.Target(prefix: url.standardizedFileURL.path, factor: f)
        }.sorted { ($0.prefix, $0.factor) < ($1.prefix, $1.factor) }
        guard targets != desqueezeTargets else { return }
        desqueezeTargets = targets
        if let dir = resolveScriptsDir {
            ResolveDesqueeze.installMenuScript(targets: targets, in: dir)
        }
    }

    private func handle(_ event: MountEvent) {
        switch event {
        case let .exited(shoot, status):
            // Only shoots we consider mounted (startup failures are alerted by `mount`,
            // unplugged disks are dropped from `mounted` before their engines stop).
            guard mounted.remove(Self.key(shoot.folder)) != nil else { return }
            gyro?.shootUnmounted(shoot)
            engineCrashed(shoot, status: status)
        }
    }

    /// Supervision: relaunch a crashed engine after 1 s, then 5 s; alert only
    /// when those relaunches fail too. A shoot whose folder is gone (disk
    /// unplugged) is left to the unplug flow.
    private func engineCrashed(_ shoot: Shoot, status: Int32) {
        let k = Self.key(shoot.folder)
        guard saved.contains(k), FileManager.default.fileExists(atPath: k) else {
            restartTasks[k] = nil
            crashes[k] = nil
            return
        }
        let now = ContinuousClock.now
        var n = crashes[k].map { now - $0.last < restartWindow ? $0.count : 0 } ?? 0
        guard n < restartDelays.count else {
            crashes[k] = nil
            restartTasks[k] = nil
            alert = String(localized: "Mounting of “\(shoot.name)” stopped and couldn't be restarted (code \(status)).", bundle: L10n.bundle)
            return
        }
        let delay = restartDelays[n]
        n += 1
        crashes[k] = (n, now)
        restartTasks[k] = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            await self.relaunch(shoot)
        }
    }

    private func relaunch(_ shoot: Shoot) async {
        let k = Self.key(shoot.folder)
        restartTasks[k] = nil
        guard saved.contains(k), !mounted.contains(k) else { return }
        guard FileManager.default.fileExists(atPath: k) else { crashes[k] = nil; return }
        do {
            guard await prepareIndex(of: shoot) else { return }
            let analysis = await SqueezeFix.analyzeDetached(shoot)
            let url = try await manager.mount(shoot, mode: mode, fixBadPixels: fixBadPixels, fixFocusPixels: fixFocusPixels,
                                              samplingFixes: analysis.fixes)
            noteMountPoint(shoot, url, analysis)
            mounted.insert(k)
            startGyro(shoot, mountPoint: url, analysis)
        } catch {
            if case let .exitedDuringStartup(status)? = error as? MountError {
                engineCrashed(shoot, status: status)
            } else {
                engineCrashed(shoot, status: -1)
            }
        }
    }

    private func cancelRestart(_ k: String) {
        restartTasks.removeValue(forKey: k)?.cancel()
        crashes[k] = nil
    }

    static func reason(_ error: Error) -> String {
        switch error as? MountError {
        case .mountPointBusy(let url): return String(localized: "the location “\(url.path)” is already in use", bundle: L10n.bundle)
        case .unmountFailed: return String(localized: "the previous mount couldn't be removed", bundle: L10n.bundle)
        case .unmountInProgress: return String(localized: "an unmount is in progress, try again", bundle: L10n.bundle)
        case .exitedDuringStartup: return String(localized: "the engine stopped during startup", bundle: L10n.bundle)
        case .startupTimedOut: return String(localized: "the mount didn't appear in time", bundle: L10n.bundle)
        case .signalFailed: return String(localized: "the engine isn't responding", bundle: L10n.bundle)
        case nil: return error.localizedDescription
        }
    }
}
