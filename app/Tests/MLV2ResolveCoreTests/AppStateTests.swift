// SPDX-License-Identifier: GPL-3.0-or-later
import XCTest
@testable import MLV2ResolveCore

@MainActor
final class AppStateTests: XCTestCase {
    var tmp: URL!
    var volume: URL!          // stands in for /Volumes/SSD
    var mountRoot: URL!
    var suite: String!
    var defaults: UserDefaults!
    var launcher: FakeLauncher!
    var unmounter: FakeUnmounter!

    override func setUp() async throws {
        L10n.bundle = L10nTests.bundle("en")
        let fm = FileManager.default
        tmp = fm.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("AppStateTests-\(UUID().uuidString)", isDirectory: true)
        volume = tmp.appendingPathComponent("SSD", isDirectory: true)
        mountRoot = tmp.appendingPathComponent("mounts", isDirectory: true)
        try fm.createDirectory(at: volume, withIntermediateDirectories: true)
        try fm.createDirectory(at: mountRoot, withIntermediateDirectories: true)
        suite = UUID().uuidString
        defaults = UserDefaults(suiteName: suite)
        unmounter = FakeUnmounter()
        launcher = FakeLauncher(unmounter: unmounter)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: tmp)
    }

    // MARK: Helpers

    func testCreatedResolvePresetsPromptToOpenResolveWithoutRunningScript() async throws {
        let state = AppState(manager: makeManager(), defaults: defaults, scan: ShootScanner.scan,
                             resolveRunner: { _ in
                                 XCTFail("Resolve is closed while presets are created")
                                 return ""
                             }, prepareResolvePresets: { _ in .created })
        let result = await state.desqueezeInResolve()
        XCTAssertEqual(result?.text, ResolvePresets.createdMessage())
        XCTAssertEqual(result?.isError, false)
        XCTAssertFalse(state.desqueezing)
        XCTAssertNil(state.resolveReachable)
    }

    func testOpenResolveLaunchesOnceAndExplainsEmptyMountedMedia() async {
        let state = makeState()
        var launches = 0
        let result = await state.openResolveProjects(launch: { launches += 1 }, confirmSwitch: { _, _ in
            XCTFail("No mounted projects to switch"); return false
        })
        XCTAssertEqual(launches, 1)
        XCTAssertFalse(state.openingResolve)
        XCTAssertFalse(result?.isError ?? true)
    }

    func makeManager(readinessTimeout: Duration = .seconds(2)) -> MountManager {
        MountManager(mlvfs: URL(fileURLWithPath: "/opt/engine/mlvfs"),
                            fpmDir: URL(fileURLWithPath: "/opt/engine/fpm", isDirectory: true),
                            indexDir: tmp.appendingPathComponent("index", isDirectory: true),
                            paths: MountPaths(root: mountRoot), launcher: launcher, unmounter: unmounter,
                            readinessTimeout: readinessTimeout, pollInterval: .milliseconds(5))
    }

    func makeState(_ manager: MountManager? = nil,
                   restartDelays: [Duration] = [.milliseconds(10), .milliseconds(30)]) -> AppState {
        AppState(manager: manager ?? makeManager(), defaults: defaults, scan: ShootScanner.scan,
                 restartDelays: restartDelays)
    }

    /// Creates `<volume>/<name>/A001.MLV` and returns the shoot folder.
    @discardableResult
    func makeShootFolder(_ name: String, in parent: URL? = nil) throws -> URL {
        let dir = (parent ?? volume).appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: dir.appendingPathComponent("A001.MLV").path, contents: Data())
        return dir
    }

    func key(_ url: URL) -> String { AppState.key(url) }

    var savedMounts: [String] { defaults.stringArray(forKey: "mountedShoots") ?? [] }

    func shoot(_ state: AppState, _ name: String) throws -> Shoot {
        try XCTUnwrap(state.shoots.first { $0.name == name })
    }

    func waitUntil(_ timeout: Double = 2, _ condition: @escaping @MainActor () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    // MARK: Brief tests

    func testLastFolderRemembered() async throws {
        try makeShootFolder("Tournage 1")
        let first = makeState()
        await first.add(folders: [volume])
        XCTAssertEqual(first.folders.map(key), [key(volume)])
        XCTAssertEqual(first.shoots.map(\.name), ["Tournage 1"])
        XCTAssertNotNil(defaults.data(forKey: "lastFolder"))

        let second = makeState()
        XCTAssertEqual(second.folders.map(key), [key(volume)])
        await second.restore()
        XCTAssertEqual(second.shoots.map(\.name), ["Tournage 1"])
    }

    func testRestoreRemountsExistingOnly() async throws {
        let a = try makeShootFolder("A")
        let missing = volume.appendingPathComponent("Disparu", isDirectory: true).path
        defaults.set([key(a), missing], forKey: "mountedShoots")
        let manager = makeManager()
        let state = makeState(manager)
        await state.restore()
        XCTAssertEqual(state.mounted, [key(a)])
        let mounted = await manager.mounted
        XCTAssertEqual(mounted.keys.map { key($0.folder) }, [key(a)])
        XCTAssertNil(state.alert)
        XCTAssertEqual(launcher.processes.count, 1)
    }

    func testConcurrentTogglesMountOnce() async throws {
        try makeShootFolder("A")
        let manager = makeManager()
        let state = makeState(manager)
        await state.add(folders: [volume])
        let a = try shoot(state, "A")
        async let t1: Void = state.toggle(a)
        async let t2: Void = state.toggle(a)
        _ = await (t1, t2)
        XCTAssertEqual(launcher.processes.count, 1)
        XCTAssertEqual(state.mounted.count, 1)
        XCTAssertTrue(state.busy.isEmpty)
    }

    func testUnplugUnmountsAndAlerts() async throws {
        try makeShootFolder("A")
        let manager = makeManager()
        let state = makeState(manager)
        await state.add(folders: [volume])
        await state.toggle(try shoot(state, "A"))
        XCTAssertEqual(state.mounted.count, 1)

        await state.volumeWillUnmount(volume)
        XCTAssertTrue(state.mounted.isEmpty)
        let mounted = await manager.mounted
        XCTAssertTrue(mounted.isEmpty)
        XCTAssertEqual(state.alert, "Disk “SSD” was unplugged")
        XCTAssertEqual(savedMounts, [key(volume.appendingPathComponent("A"))])
    }

    func testShootIsIndexedBeforeItsMount() async throws {
        try makeShootFolder("A")
        let (steps, feed) = AsyncStream.makeStream(of: ShootIndexer.Progress.self)
        let state = AppState(manager: makeManager(), defaults: defaults, scan: ShootScanner.scan, indexer: { _, progress in
            for await step in steps { progress(step) }
        })
        await state.add(folders: [volume])
        let shoot = try shoot(state, "A")
        let mounting = Task { await state.toggle(shoot) }
        feed.yield(.init(done: 1, total: 3))
        for _ in 0..<200 where state.preparing[key(shoot.folder)]?.total != 3 { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(state.preparing[key(shoot.folder)], .init(done: 1, total: 3))
        XCTAssertTrue(state.isBusy(shoot))
        XCTAssertTrue(launcher.processes.isEmpty)
        feed.finish()
        await mounting.value
        XCTAssertEqual(launcher.processes.count, 1)
        XCTAssertEqual(state.mounted.count, 1)
        XCTAssertFalse(state.isBusy(shoot))
    }

    func testUnplugDuringPreparationDoesNotMount() async throws {
        try makeShootFolder("A")
        let state = AppState(manager: makeManager(), defaults: defaults, scan: ShootScanner.scan, indexer: { _, _ in
            try? await Task.sleep(for: .seconds(30))
        })
        await state.add(folders: [volume])
        let shoot = try shoot(state, "A")
        let mounting = Task { await state.toggle(shoot) }
        for _ in 0..<200 where state.preparing.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        await state.toggle(shoot) // ignored while it is prepared
        await state.volumeWillUnmount(volume)
        await mounting.value
        XCTAssertTrue(launcher.processes.isEmpty)
        XCTAssertTrue(state.mounted.isEmpty)
        XCTAssertTrue(state.preparing.isEmpty)
    }

    func testIndexerReadsEngineProgressAndStopsWhenCancelled() async throws {
        XCTAssertEqual(ShootIndexer.parse("INDEX 0 136"), .init(done: 0, total: 136))
        XCTAssertNil(ShootIndexer.parse("INDEX 5 2"))
        XCTAssertNil(ShootIndexer.parse("other"))
        try makeShootFolder("A")
        let engine = tmp.appendingPathComponent("engine.sh")
        try "#!/bin/sh\necho INDEX 0 2\necho INDEX 1 2\nexec sleep 30\n".write(to: engine, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: engine.path)
        let shoot = try XCTUnwrap(try ShootScanner.scan(volume).first)
        let seen = Locked<[ShootIndexer.Progress]>([])
        let run = ShootIndexer.engine(mlvfs: engine, indexDir: tmp)
        let task = Task { await run(shoot) { step in seen.mutate { $0.append(step) } } }
        for _ in 0..<1000 where seen.get().count < 2 { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(seen.get(), [.init(done: 0, total: 2), .init(done: 1, total: 2)])
        let start = ContinuousClock.now
        task.cancel()
        await task.value
        XCTAssertLessThan(start.duration(to: .now), .seconds(5))
    }

    func testListingOfMountedClipsStopsWhenCancelled() async throws {
        let a = try makeShootFolder("A")
        for i in 2...9 { try Data().write(to: a.appendingPathComponent("A00\(i).MLV")) }
        let shoot = try XCTUnwrap(try ShootScanner.scan(volume).first), mount = mountRoot!
        let seen = Locked(0)
        await Task.detached {
            _ = ResolveProject.discover(shoot, mount: mount, corrections: [:]) { done, _, _ in
                if done == 0 { seen.mutate { $0 += 1 } }
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }.value
        XCTAssertGreaterThan(shoot.clips.count, 1)
        XCTAssertEqual(seen.get(), 1)
    }

    func testReplugRemounts() async throws {
        try makeShootFolder("A")
        let manager = makeManager()
        let state = makeState(manager)
        await state.add(folders: [volume])
        await state.toggle(try shoot(state, "A"))
        let before = await manager.mounted.values.first
        await state.volumeWillUnmount(volume)

        await state.volumeDidMount(volume)
        XCTAssertEqual(state.mounted, [key(volume.appendingPathComponent("A"))])
        let after = await manager.mounted.values.first
        XCTAssertNotNil(after)
        XCTAssertEqual(after.map(key), before.map(key))
        XCTAssertNil(state.alert)
    }

    func testModePersistsAndApplies() async throws {
        try makeShootFolder("A")
        let state = makeState()
        XCTAssertEqual(state.mode, .montageFluide)
        await state.add(folders: [volume])
        await state.toggle(try shoot(state, "A"))
        await state.setMode(.qualiteEtalonnage)
        XCTAssertEqual(state.mode, .qualiteEtalonnage)
        XCTAssertEqual(defaults.integer(forKey: "dualISOMode"), 2)
        XCTAssertEqual(launcher.processes.first?.signals, [SIGUSR2])
        XCTAssertNil(state.alert)

        let reloaded = makeState()
        XCTAssertEqual(reloaded.mode, .qualiteEtalonnage)
    }

    // MARK: Extra

    func testEngineCrashIsRelaunched() async throws {
        try makeShootFolder("A")
        let manager = makeManager()
        let state = makeState(manager)
        await state.add(folders: [volume])
        await state.toggle(try shoot(state, "A"))
        XCTAssertEqual(state.mounted.count, 1)

        try XCTUnwrap(launcher.processes.last).exit(9)
        await waitUntil { self.launcher.processes.count == 2 && state.mounted.count == 1 }
        XCTAssertEqual(launcher.processes.count, 2, "engine relaunched")
        XCTAssertTrue(try XCTUnwrap(launcher.processes.last).isRunning)
        XCTAssertEqual(state.mounted, [key(volume.appendingPathComponent("A"))])
        let mounted = await manager.mounted
        XCTAssertEqual(mounted.count, 1)
        XCTAssertNil(state.alert, "a successful relaunch is silent")
        XCTAssertEqual(savedMounts, [key(volume.appendingPathComponent("A"))])
    }

    func testEngineCrashingThreeTimesAlertsAndStaysUnmounted() async throws {
        try makeShootFolder("A")
        let state = makeState()
        await state.add(folders: [volume])
        await state.toggle(try shoot(state, "A"))
        for attempt in 1...3 {
            try XCTUnwrap(launcher.processes.last).exit(9)
            if attempt < 3 {
                await waitUntil { self.launcher.processes.count == attempt + 1 && state.mounted.count == 1 }
                XCTAssertEqual(launcher.processes.count, attempt + 1, "relaunch \(attempt)")
                XCTAssertNil(state.alert)
            }
        }
        await waitUntil { state.alert != nil }
        XCTAssertEqual(state.alert, "Mounting of “A” stopped and couldn't be restarted (code 9).")
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(launcher.processes.count, 3, "no relaunch after two retries")
        XCTAssertTrue(state.mounted.isEmpty)
        XCTAssertEqual(savedMounts, [key(volume.appendingPathComponent("A"))], "kept for the next launch")
    }

    func testRelaunchThatFailsAtStartupCountsAsRetry() async throws {
        try makeShootFolder("A")
        let state = makeState()
        await state.add(folders: [volume])
        await state.toggle(try shoot(state, "A"))
        launcher.mountsAppear.set(false) // relaunches never come up
        try XCTUnwrap(launcher.processes.last).exit(4)
        await waitUntil(8) { state.alert != nil }
        XCTAssertTrue(state.alert?.hasPrefix("Mounting of “A” stopped and couldn't be restarted") ?? false,
                      state.alert ?? "nil")
        XCTAssertEqual(launcher.processes.count, 3)
        XCTAssertTrue(state.mounted.isEmpty)
    }

    func testCrashWithFolderGoneIsNotRetried() async throws {
        let a = try makeShootFolder("A")
        let state = makeState()
        await state.add(folders: [volume])
        await state.toggle(try shoot(state, "A"))
        try FileManager.default.removeItem(at: a) // the disk went away under the engine
        try XCTUnwrap(launcher.processes.last).exit(6)
        await waitUntil { state.mounted.isEmpty }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(state.mounted.isEmpty)
        XCTAssertEqual(launcher.processes.count, 1, "no relaunch when the folder is gone")
        XCTAssertNil(state.alert, "left to the unplug flow")
        XCTAssertEqual(savedMounts, [key(a)], "kept for a replug")
    }

    func testUnmountAllCancelsPendingRelaunch() async throws {
        try makeShootFolder("A")
        let state = makeState(restartDelays: [.milliseconds(200), .milliseconds(200)])
        await state.add(folders: [volume])
        await state.toggle(try shoot(state, "A"))
        try XCTUnwrap(launcher.processes.last).exit(9)
        await waitUntil { state.mounted.isEmpty }
        await state.unmountAll()
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(launcher.processes.count, 1)
        XCTAssertTrue(state.mounted.isEmpty)
        XCTAssertTrue(savedMounts.isEmpty)
    }

    func testMountFailureAlertsAndDoesNotSave() async throws {
        try makeShootFolder("A")
        launcher.mountsAppear.set(false)
        let state = makeState(makeManager(readinessTimeout: .milliseconds(100)))
        await state.add(folders: [volume])
        await state.toggle(try shoot(state, "A"))
        XCTAssertTrue(state.mounted.isEmpty)
        XCTAssertEqual(state.alert, "Couldn't mount “A”: the mount didn't appear in time.")
        XCTAssertTrue(savedMounts.isEmpty)
    }

    func testDeliberateUnmountForgetsShoot() async throws {
        try makeShootFolder("A")
        let state = makeState()
        await state.add(folders: [volume])
        let a = try shoot(state, "A")
        await state.toggle(a)
        await state.toggle(a)
        XCTAssertTrue(state.mounted.isEmpty)
        XCTAssertTrue(savedMounts.isEmpty)
    }
}

// MARK: Task 11: pixel fixes, info, alert clearing
extension AppStateTests {
    func testPixelTogglesReachNextMount() async throws {
        try makeShootFolder("A")
        let state = makeState()
        XCTAssertTrue(state.fixBadPixels && state.fixFocusPixels)
        await state.add(folders: [volume])
        let a = try shoot(state, "A")
        await state.toggle(a)
        var args = try XCTUnwrap(launcher.processes.last).args
        XCTAssertTrue(args.contains("--bad-pix"))
        XCTAssertFalse(args.contains("--no-focus-pixels"))
        await state.toggle(a) // unmount
        state.fixBadPixels = false
        state.fixFocusPixels = false
        await state.toggle(a)
        args = try XCTUnwrap(launcher.processes.last).args
        XCTAssertFalse(args.contains("--bad-pix"))
        XCTAssertTrue(args.contains("--no-focus-pixels"))
        // persisted
        let other = makeState()
        XCTAssertFalse(other.fixBadPixels)
        XCTAssertFalse(other.fixFocusPixels)
    }

    func testSqueezeInfoOncePerShoot() async throws {
        let dir = try makeShootFolder("Ana")
        try SyntheticMLV.data(sampling: (1, 2, 1, 0)).write(to: dir.appendingPathComponent("A001.MLV"))
        let state = makeState()
        await state.add(folders: [volume])
        let s = try shoot(state, "Ana")
        await state.toggle(s)
        XCTAssertEqual(state.info, "Anamorphic shoot 1x3: in Resolve, go to the Color page → Sizing → Input Sizing and set Width to 3.")
        state.clearInfo()
        XCTAssertNil(state.info)
        await state.toggle(s)
        await state.toggle(s)
        XCTAssertNil(state.info)
    }

    /// The first clip's header says 1x1 among 1x3 clips: the engine gets the fix, the shoot is 1x3 and the
    /// user is told once.
    func testWrongAnamorphicHeaderIsCorrectedFromMajority() async throws {
        let dir = try makeShootFolder("Ana")
        let size = (1600, 2008)
        try SyntheticMLV.data(sampling: (1, 0, 1, 0), size: size).write(to: dir.appendingPathComponent("A001.MLV"))
        try SyntheticMLV.data(sampling: (1, 2, 1, 0), size: size).write(to: dir.appendingPathComponent("A002.MLV"))
        try SyntheticMLV.data(sampling: (1, 2, 1, 0), size: size).write(to: dir.appendingPathComponent("A003.MLV"))
        let state = makeState()
        await state.add(folders: [volume])
        let s = try shoot(state, "Ana")
        await state.toggle(s)
        let args = try XCTUnwrap(launcher.processes.last).args
        XCTAssertTrue(args.contains("--sampling-fix=A001.MLV:3x1"), "\(args)")
        XCTAssertEqual(state.info, "Anamorphic shoot 1x3: in Resolve, go to the Color page → Sizing → Input Sizing and set Width to 3."
                       + "\n\nA001: header says 1x1, corrected to 1x3 like the other clips")
        XCTAssertEqual(state.desqueezeTargets.map(\.factor), [3])
        state.clearInfo()
        await state.toggle(s)
        await state.toggle(s)
        XCTAssertNil(state.info, "told once per shoot")
        XCTAssertTrue(try XCTUnwrap(launcher.processes.last).args.contains("--sampling-fix=A001.MLV:3x1"))
    }

    /// The corrections are recomputed on every mount: a clip added since the last one is taken into account.
    func testSamplingFixRecomputedOnRemount() async throws {
        let dir = try makeShootFolder("Grow")
        for n in ["A001", "A002", "A003"] {
            try SyntheticMLV.data(sampling: (1, 2, 1, 0), size: (1600, 2008)).write(to: dir.appendingPathComponent("\(n).MLV"))
        }
        let state = makeState()
        await state.add(folders: [volume])
        await state.toggle(try shoot(state, "Grow"))
        XCTAssertFalse(try XCTUnwrap(launcher.processes.last).args.contains { $0.hasPrefix("--sampling-fix") })
        await state.toggle(try shoot(state, "Grow"))  // unmount
        try SyntheticMLV.data(sampling: (1, 0, 1, 0), size: (1600, 2008)).write(to: dir.appendingPathComponent("A004.MLV"))
        state.clearInfo()
        await state.add(folders: [volume])  // rescan
        await state.toggle(try shoot(state, "Grow"))
        XCTAssertTrue(try XCTUnwrap(launcher.processes.last).args.contains("--sampling-fix=A004.MLV:3x1"))
        XCTAssertEqual(state.info, "A004: header says 1x1, corrected to 1x3 like the other clips")
    }

    func testNoSamplingFixWithoutDisagreement() async throws {
        let dir = try makeShootFolder("Plain")
        try SyntheticMLV.data(sampling: (1, 2, 1, 0), size: (1600, 2008)).write(to: dir.appendingPathComponent("A001.MLV"))
        let state = makeState()
        await state.add(folders: [volume])
        await state.toggle(try shoot(state, "Plain"))
        XCTAssertFalse(try XCTUnwrap(launcher.processes.last).args.contains { $0.hasPrefix("--sampling-fix") })
    }

    func testDesqueezeTargetsMenuScriptAndHint() async throws {
        let ana = try makeShootFolder("Ana")
        try SyntheticMLV.data(sampling: (1, 2, 1, 0)).write(to: ana.appendingPathComponent("A001.MLV"))
        let ana2 = try makeShootFolder("Ana2")
        try SyntheticMLV.data(sampling: (1, 2, 1, 0)).write(to: ana2.appendingPathComponent("A001.MLV"))
        try makeShootFolder("Plain")
        let scripts = tmp.appendingPathComponent("Scripts/Utility", isDirectory: true)
        let scriptsSeen = Locked<[String]>([])
        let runner: ResolveDesqueeze.Runner = { script in
            scriptsSeen.mutate { $0.append(script) }
            return "RESULT applied=2 already=0 other_preset=0 missing_preset= no_resolve=0 no_project=0 dry_run=0 product=DaVinci Resolve Studio"
        }
        let state = AppState(manager: makeManager(), defaults: defaults, scan: ShootScanner.scan,
                             resolveRunner: runner, resolveScriptsDir: scripts)
        await state.add(folders: [volume])
        await state.toggle(try shoot(state, "Plain"))
        XCTAssertEqual(state.desqueezeTargets, [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: scripts.appendingPathComponent(ResolveDesqueeze.menuScriptName).path), "nothing squeezed: no desqueeze script yet")

        await state.toggle(try shoot(state, "Ana"))
        let prefix = mountRoot.appendingPathComponent("Ana").standardizedFileURL.path
        XCTAssertEqual(state.desqueezeTargets, [ResolveDesqueeze.Target(prefix: prefix, factor: 3)])
        let menu = try String(contentsOf: scripts.appendingPathComponent(ResolveDesqueeze.menuScriptName), encoding: .utf8)
        XCTAssertTrue(menu.contains(prefix))
        XCTAssertFalse(state.info?.contains("Desqueeze in Resolve") ?? true, "unknown: manual hint only")

        XCTAssertNil(state.resolveReachable)
        let result = await state.desqueezeInResolve()
        XCTAssertEqual(result?.text, "2 clips desqueezed in Resolve.")
        XCTAssertEqual(result?.isError, false)
        XCTAssertEqual(state.resolveReachable, true)
        XCTAssertFalse(state.desqueezing)
        XCTAssertTrue(scriptsSeen.get().first?.contains(prefix) ?? false)

        await state.toggle(try shoot(state, "Ana2"))
        XCTAssertEqual(state.info, "Anamorphic shoot 1x3: in Resolve, go to the Color page → Sizing → Input Sizing and set Width to 3. Or use Desqueeze in Resolve.")
        XCTAssertEqual(state.desqueezeTargets.count, 2)

        await state.toggle(try shoot(state, "Ana"))
        await state.toggle(try shoot(state, "Ana2"))
        XCTAssertEqual(state.desqueezeTargets, [])
        let emptied = try String(contentsOf: scripts.appendingPathComponent(ResolveDesqueeze.menuScriptName), encoding: .utf8)
        XCTAssertFalse(emptied.contains(prefix))
    }

    func testFailedDesqueezeKeepsManualHint() async throws {
        let ana = try makeShootFolder("Ana")
        try SyntheticMLV.data(sampling: (1, 2, 1, 0)).write(to: ana.appendingPathComponent("A001.MLV"))
        let state = AppState(manager: makeManager(), defaults: defaults, scan: ShootScanner.scan,
                             resolveRunner: { _ in "RESULT applied=0 already=0 other_preset=0 missing_preset= no_resolve=1 no_project=0 dry_run=0 product=" })
        let result = await state.desqueezeInResolve()
        XCTAssertEqual(result?.isError, true)
        XCTAssertEqual(state.resolveReachable, false)
        await state.add(folders: [volume])
        await state.toggle(try shoot(state, "Ana"))
        XCTAssertEqual(state.info, "Anamorphic shoot 1x3: in Resolve, go to the Color page → Sizing → Input Sizing and set Width to 3.")
    }

    func testNoInfoForPlainShootAndClearAlert() async throws {
        try makeShootFolder("A")
        let state = makeState()
        await state.add(folders: [volume])
        await state.toggle(try shoot(state, "A"))
        XCTAssertNil(state.info)
        await state.volumeWillUnmount(volume)
        XCTAssertNotNil(state.alert)
        state.clearAlert()
        XCTAssertNil(state.alert)
    }
}

extension AppStateTests {
    func testModeSwitchFailureAlertsWithShootName() async throws {
        try makeShootFolder("A")
        let state = makeState()
        await state.add(folders: [volume])
        await state.toggle(try shoot(state, "A"))
        launcher.processes[0].failsSignals.set(true)
        await state.setMode(.qualiteEtalonnage)
        XCTAssertEqual(state.alert, "Dual ISO mode couldn't be applied to: A.")
        XCTAssertEqual(AppState.reason(MountError.signalFailed(errno: ESRCH)), "the engine isn't responding")
    }

    func testQualityModeHintOnce() async {
        let state = makeState()
        await state.setMode(.montageFluide)
        XCTAssertNil(state.info)
        await state.setMode(.qualiteEtalonnage)
        XCTAssertEqual(state.info, "In Resolve, select the clips, then right-click → Refresh.")
        state.clearInfo()
        await state.setMode(.montageFluide)
        await state.setMode(.qualiteEtalonnage)
        XCTAssertNil(state.info)
    }
}

extension AppStateTests {
    func testUnmountAllCoversOtherFolders() async throws {
        let a = try makeShootFolder("A")
        let other = tmp.appendingPathComponent("Other", isDirectory: true)
        let b = try makeShootFolder("B", in: other)
        defaults.set([key(a), key(b)], forKey: "mountedShoots")
        let state = makeState()
        await state.add(folders: [volume])
        await state.restore()
        XCTAssertEqual(state.mounted, [key(a), key(b)])
        await state.unmountAll()
        XCTAssertTrue(state.mounted.isEmpty)
        XCTAssertTrue(savedMounts.isEmpty)
        XCTAssertNil(state.alert)
        XCTAssertEqual(unmounter.unmounted.count, 2)
    }
}

extension AppStateTests {
    func testSameNameOnTwoDisksGetsCollisionNotice() async throws {
        try makeShootFolder("Jour 1")
        let other = tmp.appendingPathComponent("Other", isDirectory: true)
        try makeShootFolder("Jour 1", in: other)
        let manager = makeManager()
        let state = makeState(manager)
        await state.add(folders: [volume])
        await state.toggle(try shoot(state, "Jour 1"))
        XCTAssertNil(state.info, "first one gets the plain name")
        await state.add(folders: [other])
        let second = try XCTUnwrap(state.shoots(in: other).first)
        await state.toggle(second)
        let all = await manager.mounted
        let url = try XCTUnwrap(all[second])
        XCTAssertEqual(url.lastPathComponent, "Jour 1 (\(second.volumeName))")
        XCTAssertEqual(state.info,
                       "Two shoots are named “Jour 1”: the second is mounted as “Jour 1 (\(second.volumeName))”.")
    }
}

extension AppStateTests {
    func testToggleOffBusyShootAlertsAndStaysMounted() async throws {
        let a = try makeShootFolder("A")
        let manager = makeManager()
        let state = makeState(manager)
        await state.add(folders: [volume])
        let s = try shoot(state, "A")
        await state.toggle(s)
        let first = await manager.mounted.values.first
        let url = try XCTUnwrap(first)
        unmounter.makeBusy(url)

        await state.toggle(s)
        XCTAssertEqual(state.alert, "Couldn't unmount “A”: files may be open in Resolve.")
        XCTAssertEqual(state.mounted, [key(a)])
        XCTAssertEqual(savedMounts, [key(a)])
        XCTAssertEqual(unmounter.forced, [false])
        let mounted = await manager.mounted
        XCTAssertEqual(mounted.count, 1)

        await state.unmountAll()
        XCTAssertEqual(state.alert, "Couldn't unmount “A”: files may be open in Resolve.")
        XCTAssertEqual(state.mounted, [key(a)])
        XCTAssertEqual(unmounter.forced, [false, false], "“Unmount All” never forces")
    }

    func testUnplugForcesBusyShoot() async throws {
        try makeShootFolder("A")
        let manager = makeManager()
        let state = makeState(manager)
        await state.add(folders: [volume])
        await state.toggle(try shoot(state, "A"))
        let first = await manager.mounted.values.first
        let url = try XCTUnwrap(first)
        unmounter.makeBusy(url)
        await state.volumeWillUnmount(volume)
        XCTAssertTrue(state.mounted.isEmpty)
        XCTAssertEqual(unmounter.forced, [true])
        let mounted = await manager.mounted
        XCTAssertTrue(mounted.isEmpty)
    }
}

// MARK: Gyro sync wiring
extension AppStateTests {
    func testMountStartsGyroSyncAndUnmountStopsIt() async throws {
        let dir = try makeShootFolder("A")
        let gyro = GyroSyncCoordinator(motionRunner: { _ in [] }, defaults: defaults,
                                       backupsRoot: tmp.appendingPathComponent("backups", isDirectory: true))
        let state = AppState(manager: makeManager(), defaults: defaults, scan: ShootScanner.scan,
                             restartDelays: [.milliseconds(10)], gyro: gyro)
        await state.add(folders: [volume])
        let a = try shoot(state, "A")
        await state.toggle(a)
        let clip = key(dir.appendingPathComponent("A001.MLV"))
        await waitUntil { gyro.states[clip] != nil && gyro.states[clip] != .pending && gyro.states[clip] != .running }
        // The fake mount has no clip folder, so the clip fails; nothing is written next to the MLV.
        XCTAssertEqual(gyro.states[clip], .failed("Clip folder not found in the mount"))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), ["A001.MLV"])
        await state.toggle(a)
        XCTAssertNil(gyro.states[clip])
    }
}

extension AppStateTests {
    func testLinkedOpenPublishesProgressUntilRunnerCompletes() async throws {
        @MainActor final class Observation {
            var state: AppState?
            var progress: ResolveProject.Progress?
        }
        let observation = Observation()
        let state = AppState(manager: makeManager(), defaults: defaults, scan: ShootScanner.scan,
                         projectRunnerFactory: { onOutput in
            { _ in
                await MainActor.run { XCTAssertNotNil(observation.state?.resolveProjectProgress) }
                onOutput("PROGRESS 1/2 New clip")
                try await Task.sleep(for: .milliseconds(20))
                onOutput("PROGRESS preparing") // Late/retried stage must not rewind the bar.
                try await Task.sleep(for: .milliseconds(20))
                await MainActor.run { observation.progress = observation.state?.resolveProjectProgress }
                return "OPENED"
            }
        })
        observation.state = state
        let link = ResolveProjectStore.Link(source: "/shoot", name: "Linked", database: "Disk||Test", folder: [])
        let result = await state.openLinkedProject(link, launch: {}, confirmSwitch: { _,_ in true })
        XCTAssertEqual(result?.isError, false)
        XCTAssertTrue(observation.progress?.task.contains("1/2") == true)
        XCTAssertEqual(observation.progress?.fraction ?? -1, 0.85, accuracy: 0.001)
        XCTAssertNil(state.resolveProjectProgress)
        XCTAssertFalse(state.openingResolve)
    }

    func testSettingsRefreshKeepsLinkedOpenActionAndClearRemovesIt() async throws {
        let scripts = tmp.appendingPathComponent("resolve-scripts")
        let state = AppState(manager: makeManager(), defaults: defaults, scan: ShootScanner.scan,
                             resolveScriptsDir: scripts, projectRunner: { _ in "OPENED" })
        let link = ResolveProjectStore.Link(source:"/test/shoot", name:"Linked", database:"Disk||Test", folder:[])
        state.projects.record(link)
        let result = await state.openLinkedProject(link, launch:{}, confirmSwitch:{ _,_ in true })
        XCTAssertEqual(result?.isError, false)
        state.timelineSize = .hd
        try await Task.sleep(for: .milliseconds(50))
        let script = try String(contentsOf: scripts.appendingPathComponent(ResolveProject.menuScriptName), encoding:.utf8)
        XCTAssertTrue(script.contains("local TARGET"))
        XCTAssertFalse(script.contains("local CREATE_ONLY"))
        state.clearResolveProjectLinks()
        let cleared = try String(contentsOf: scripts.appendingPathComponent(ResolveProject.menuScriptName), encoding:.utf8)
        XCTAssertFalse(cleared.contains("local TARGET"))
        XCTAssertTrue(state.projects.links.isEmpty)
    }
}

/// Several listed folders.
extension AppStateTests {
    private func otherFolder(_ name: String = "Other") -> URL { tmp.appendingPathComponent(name, isDirectory: true) }

    func testFoldersAreListedTogetherMountedAndRemembered() async throws {
        let a = try makeShootFolder("A")
        let b = try makeShootFolder("B", in: otherFolder())
        let state = makeState()
        await state.add(folders: [volume, otherFolder()])
        await state.add(folders: [volume])  // already listed
        XCTAssertEqual(state.folders.map(key), [key(volume), key(otherFolder())])
        XCTAssertEqual(state.shoots.map(\.name), ["A", "B"])
        await state.mountAll()
        XCTAssertEqual(state.mounted, [key(a), key(b)])
        XCTAssertEqual(Set(savedMounts), [key(a), key(b)])

        let second = makeState()
        await second.restore()
        XCTAssertEqual(second.folders.map(key), [key(volume), key(otherFolder())])
        XCTAssertEqual(second.shoots.map(\.name), ["A", "B"])
    }

    func testRemovingAFolderUnmountsOnlyItsShoots() async throws {
        let a = try makeShootFolder("A")
        try makeShootFolder("B", in: otherFolder())
        let state = makeState()
        await state.add(folders: [volume, otherFolder()])
        await state.mountAll()
        await state.remove(folder: otherFolder())
        XCTAssertEqual(state.folders.map(key), [key(volume)])
        XCTAssertEqual(state.mounted, [key(a)])
        XCTAssertEqual(savedMounts, [key(a)])
        XCTAssertEqual(makeState().folders.map(key), [key(volume)])

        // Even while its disk is away; emptying the list does not bring the old single folder back.
        try FileManager.default.removeItem(at: volume)
        await state.unmountAll()
        await state.remove(folder: volume)
        try makeShootFolder("A")
        XCTAssertTrue(makeState().folders.isEmpty)
    }

    func testBusyFolderStaysListed() async throws {
        let a = try makeShootFolder("A")
        let state = makeState()
        await state.add(folders: [volume])
        await state.mountAll()
        unmounter.makeBusy(mountRoot.appendingPathComponent("A"))
        await state.remove(folder: volume)
        XCTAssertEqual(state.folders.map(key), [key(volume)])
        XCTAssertEqual(state.mounted, [key(a)])
        XCTAssertNotNil(state.alert)
    }

    func testOverlappingFoldersListAShootOnce() async throws {
        let a = try makeShootFolder("A")
        let state = makeState()
        await state.add(folders: [volume, a])
        XCTAssertEqual(state.shoots.count, 1)
        XCTAssertTrue(state.shoots(in: a).isEmpty)
        await state.mountAll()
        await state.remove(folder: volume)  // still reached through the other folder
        XCTAssertEqual(state.mounted, [key(a)])
        XCTAssertEqual(state.shoots(in: a).map(\.name), ["A"])
    }

    func testSingleFolderOfEarlierVersionsIsMigratedWithHiddenMountedShoots() async throws {
        let a = try makeShootFolder("A")
        let b = try makeShootFolder("B", in: otherFolder())
        defaults.set(try volume.bookmarkData(), forKey: "lastFolder")
        let empty = otherFolder("Empty")
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        defaults.set([key(a), key(b), key(empty), "/Volumes/Absent/C"], forKey: "mountedShoots")
        let state = makeState()
        XCTAssertEqual(state.folders.map(key), [key(volume), key(b)])
    }
}

/// Shoots mounted for the project open in Resolve.
extension AppStateTests {
    private func output(_ name: String, _ mounts: [String]) -> String {
        (["PROJECT \(ResolveOpenProject.hex("Disk||Lib")) \(ResolveOpenProject.hex(name))"]
            + mounts.map { "MOUNT " + ResolveOpenProject.hex($0) + " " + ResolveOpenProject.hex("A001MLV_1_2026") } + ["DONE"]).joined(separator: "\n")
    }

    func testOpenProjectMountsItsShootsOnce() async throws {
        let a = try makeShootFolder("A")
        try makeShootFolder("B")
        let state = makeState()
        await state.add(folders: [volume])
        let out = output("Film", ["A"])
        await state.followOpenProject(mountRoot: mountRoot) { _ in out }
        XCTAssertEqual(state.mounted, [key(a)])
        XCTAssertNil(state.info)

        // Unmounted by hand: the same project does not mount it again.
        await state.unmountAll()
        let same = String(out.prefix { !$0.isNewline }) + "\nSAME"
        let known = ResolveOpenProject.hex("Film")
        await state.followOpenProject(mountRoot: mountRoot) { script in
            XCTAssertTrue(script.contains(known), "the handled project is passed, its media are not read again")
            return same
        }
        XCTAssertTrue(state.mounted.isEmpty)

        // Resolve closed, then the project opened again.
        await state.followOpenProject(mountRoot: mountRoot, runner: nil)
        await state.followOpenProject(mountRoot: mountRoot) { _ in out }
        XCTAssertEqual(state.mounted, [key(a)])
    }

    func testOfflineMediaAreRelinkedOncePerMount() async throws {
        try makeShootFolder("A")
        let state = makeState()
        await state.add(folders: [volume])
        let out = output("Film", ["A"]), same = String(out.prefix { !$0.isNewline }) + "\nSAME"
        let calls = Relinks()
        func check(_ project: String, _ relink: String) async {
            await state.followOpenProject(mountRoot: mountRoot) { script in
                guard script.contains("RelinkClips") else { return project }
                await calls.add(script)
                return relink
            }
        }
        await check(out, "BUSY")
        await check(same, "RELINKED 2 0")
        await check(same, "RELINKED 0 0")
        var scripts = await calls.scripts
        XCTAssertEqual(scripts.count, 2, "retried after a render, then left alone")
        XCTAssertTrue(scripts[0].contains("/A/"))
        XCTAssertNil(state.info)

        // Unmounted, then mounted again by hand while the project stays open.
        await state.unmountAll()
        await check(same, "RELINKED 0 0")
        await state.mountAll()
        await check(same, "RELINKED 1 3")
        scripts = await calls.scripts
        XCTAssertEqual(scripts.count, 3)
        XCTAssertTrue(state.info?.contains("3 media of the project “Film”") ?? false, state.info ?? "")
    }

    private actor Relinks {
        var scripts: [String] = []
        func add(_ s: String) { scripts.append(s) }
    }

    /// The real script against a stand-in Resolve: only the offline clips of the mounted shoot are touched.
    func testRelinkScript() async throws {
        guard ResolveDesqueeze.fuscriptURL() != nil else { throw XCTSkip("Resolve is not installed") }
        func fake(_ rendering: Bool) -> String { """
        local function clip(p,s) local c={s=s}; c.GetClipProperty=function(_,n) if n=='File Path' then return p end return c.s end; return c end
        local sub={GetClipList=function() return {clip('/M/A/y/b.dng','Offline'),clip('/M/A/lost/c.dng','Offline'),__flags=0} end,GetSubFolderList=function() return {__flags=0} end}
        local list={clip('/M/A/x/a.dng','Offline'),clip('/M/A/x/a.wav','Offline'),clip('/M/A/z/on.dng','Online'),clip('/M/B/x/a.dng','Offline'),clip('','Offline'),__flags=0}
        local root={GetClipList=function() return list end,GetSubFolderList=function() return {sub,__flags=0} end}
        local pool={GetRootFolder=function() return root end,RelinkClips=function(_,clips,dir) print('CALL',#clips,dir); if dir=='/M/A/lost' then return false end; for _,c in ipairs(clips) do c.s='Online' end; return true end}
        local project={GetName=function() return 'Été' end,GetMediaPool=function() return pool end,IsRenderingInProgress=function() return \(rendering) end}
        resolve={GetProjectManager=function() return {GetCurrentDatabase=function() return {DbType='Disk',DbName='Lib'} end,GetCurrentProject=function() return project end} end}

        """ }
        let run = ResolveDesqueeze.fuscriptRunner(timeout: 20), a = [URL(fileURLWithPath: "/M/A", isDirectory: true)]
        let id = ResolveOpenProject.Identity(database: "Disk||Lib", name: "Été")
        async let first = run(fake(false) + ResolveOpenProject.relinkScript(mounts: a, project: id))
        async let rendering = run(fake(true) + ResolveOpenProject.relinkScript(mounts: a, project: id))
        async let other = run(fake(false) + ResolveOpenProject.relinkScript(mounts: a, project: .init(database: "Disk||Lib", name: "Autre")))
        let outputs = try await (first, rendering, other)
        XCTAssertEqual(ResolveOpenProject.parseRelink(outputs.0), .done(online: 3, offline: 1), outputs.0)
        XCTAssertEqual(outputs.0.components(separatedBy: "CALL").count - 1, 3, outputs.0)
        XCTAssertFalse(outputs.0.contains("/M/B"), outputs.0)
        XCTAssertTrue(outputs.0.contains("PROGRESS 3 3"), outputs.0)
        XCTAssertEqual(ResolveOpenProject.parseRelink(outputs.1), .busy)
        XCTAssertEqual(ResolveOpenProject.parseRelink(outputs.2), .skipped)
        XCTAssertFalse((outputs.1 + outputs.2).contains("CALL"))
    }

    func testOpenProjectMountsLinkedShootOutsideTheList() async throws {
        let b = try makeShootFolder("B", in: otherFolder())
        let state = makeState()
        state.projects.record(.init(source: key(b), name: "Film", database: "Disk||Lib", folder: []))
        state.projects.record(.init(source: key(try makeShootFolder("C")), name: "Film", database: "Disk||Another", folder: []))
        let out = output("Film", ["B"])
        await state.followOpenProject(mountRoot: mountRoot) { _ in out }
        XCTAssertEqual(state.mounted, [key(b)])
        XCTAssertNil(state.info)
    }

    func testMissingShootIsMountedOnceItsFolderIsAdded() async throws {
        let state = makeState()
        let out = output("Film", ["A"])
        await state.followOpenProject(mountRoot: mountRoot) { _ in out }
        XCTAssertTrue(state.mounted.isEmpty)
        XCTAssertTrue(state.info?.contains("“A”") ?? false)
        let a = try makeShootFolder("A")
        await state.add(folders: [volume])
        XCTAssertEqual(state.mounted, [key(a)])
    }

    func testOpenProjectLeavesAmbiguousNamesAndCanBeDisabled() async throws {
        try makeShootFolder("A")
        try makeShootFolder("A", in: otherFolder())
        let b = try makeShootFolder("B")
        let state = makeState()
        await state.add(folders: [volume, otherFolder()])
        let out = output("Film", ["A", "B"])
        state.followsOpenProject = false
        await state.followOpenProject(mountRoot: mountRoot) { _ in XCTFail("disabled"); return out }
        XCTAssertFalse(makeState().followsOpenProject)
        state.followsOpenProject = true
        await state.followOpenProject(mountRoot: mountRoot) { _ in out }
        XCTAssertEqual(state.mounted, [key(b)])
    }

    func testProjectLinkFollowsAShootMovedToAnotherDisk() async throws {
        let old = "/Volumes/Absent/A", new = try makeShootFolder("A")
        let state = makeState()
        await state.add(folders: [volume])
        state.projects.record(.init(source: old, name: "Film", database: "Disk||Lib", folder: ["F"]))
        // Same folder name but other clips: another shoot.
        let other = output("Film", ["A"]).replacingOccurrences(of: ResolveOpenProject.hex("A001MLV"), with: ResolveOpenProject.hex("Z999MLV"))
        await state.followOpenProject(mountRoot: mountRoot) { _ in other }
        XCTAssertTrue(state.mounted.isEmpty)
        XCTAssertEqual(state.projects.links.map(\.source), [old])

        await state.followOpenProject(mountRoot: mountRoot, runner: nil)
        let out = output("Film", ["A"])
        await state.followOpenProject(mountRoot: mountRoot) { _ in out }
        XCTAssertEqual(state.mounted, [key(new)])
        XCTAssertEqual(state.projects.links, [.init(source: key(new), name: "Film", database: "Disk||Lib", folder: ["F"])])
    }

    func testProjectLinkFollowsAMovedShootOnMountWhenItsClipsAreKnown() async throws {
        let new = try makeShootFolder("A")
        let gyro = GyroSyncCoordinator(motionRunner: { _ in throw CancellationError() }, defaults: defaults, backupsRoot: tmp)
        let state = AppState(manager: makeManager(), defaults: defaults, scan: ShootScanner.scan, gyro: gyro)
        await state.add(folders: [volume])
        state.projects.record(.init(source: "/Volumes/Absent/A", name: "Film", database: "Disk||Lib", folder: []))
        await state.mountAll()
        XCTAssertEqual(state.projects.links.map(\.source), ["/Volumes/Absent/A"], "the name alone is not enough")
        await state.unmountAll()
        defaults.set(["/Volumes/Absent/A/A001.MLV"], forKey: "gyroWritten")
        await state.mountAll()
        XCTAssertEqual(state.projects.links.map(\.source), [key(new)])
    }

    /// The real script against a stand-in Resolve, run by Resolve's own Lua when it is installed.
    /// Like Resolve's, the lists also hold a numeric `__flags` field.
    func testCurrentProjectScript() async throws {
        guard ResolveDesqueeze.fuscriptURL() != nil else { throw XCTSkip("Resolve is not installed") }
        let fake = """
        local function clip(p) return {GetClipProperty=function() return p end} end
        local sub={GetClipList=function() return {clip('/M/Jour 1/x/a.dng'),clip('/M/A/y/b.dng'),__flags=0} end,GetSubFolderList=function() return {__flags=0} end}
        local root={GetClipList=function() return {clip('/M/A/x/a.dng'),clip('/other/M/B/c.mov'),clip(''),__flags=0} end,GetSubFolderList=function() return {sub,__flags=0} end}
        local project={GetName=function() return 'Été' end,GetMediaPool=function() return {GetRootFolder=function() return root end} end}
        resolve={GetProjectManager=function() return {GetCurrentDatabase=function() return {DbType='Disk',DbName='Lib'} end,GetCurrentProject=function() return project end} end}

        """
        let run = ResolveDesqueeze.fuscriptRunner(timeout: 20), root = URL(fileURLWithPath: "/M", isDirectory: true)
        let id = ResolveOpenProject.Identity(database: "Disk||Lib", name: "Été")
        async let first = run(fake + ResolveOpenProject.script(mountRoot: root, known: nil))
        async let again = run(fake + ResolveOpenProject.script(mountRoot: root, known: id))
        let outputs = try await (first, again)
        XCTAssertEqual(ResolveOpenProject.parse(outputs.0), .open(id, mounts: [.init(name: "A", clips: ["x", "y"]), .init(name: "Jour 1", clips: ["x"])]), outputs.0)
        XCTAssertEqual(ResolveOpenProject.parse(outputs.1), .open(id, mounts: nil), outputs.1)
    }
}
