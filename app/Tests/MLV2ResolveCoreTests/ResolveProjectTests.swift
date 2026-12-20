// SPDX-License-Identifier: GPL-3.0-or-later
import XCTest
@testable import MLV2ResolveCore

final class ResolveProjectTests: XCTestCase {
    typealias RP = ResolveProject
    func clip(_ name: String, width: Int = 1600, height: Int = 2008, factor: Int = 3, fps: Double = 25) -> RP.Media {
        .init(name: name, directory: "/mount/\(name)", pattern: "/mount/\(name)/\(name)_%06d.dng",
              first: 0, last: 99, wav: "/mount/\(name)/\(name).wav", width: width, height: height, factor: factor, fps: fps)
    }
    @MainActor
    func testLinkedImportFailureIsReportedAfterOpening() async {
        let link = ResolveProjectStore.Link(source: "/shoot", name: "Existing", database: "db", folder: [])
        let result = await RP.open(link: link, runner: { _ in "OPENED\nERROR DNG import refused" }, confirmSwitch: { _,_ in false })
        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.text.contains("DNG import refused"))
    }

    func testLinkedUpdateRequiresConsentAndOnlyProcessesMissingClips() async throws {
        try XCTSkipUnless(ResolveDesqueeze.fuscriptURL() != nil, "Resolve Lua interpreter unavailable")
        let media = [RP.ShootMedia(name: "20261025", media: [clip("a"), clip("b")])]
        let setup = "existing=true; currentName='20261025'\n"
        let probe = RP.script(shoots: media, linkedUpdate: true)
        let add = RP.script(shoots: media, linkedUpdate: true, approvedNewClips: true)
        let output = try await ResolveDesqueeze.fuscriptRunner()(fixture + "\n" + setup + probe +
            "\nassert(imports==0 and settings==0 and rushs==0)\n" + add +
            "\nassert(imports==4 and syncs==2 and settings==0 and rushs==0 and sizingAppliedCount==2)\n" + probe +
            "\nassert(imports==4); print('LINKED_VERIFIED')")
        XCTAssertTrue(output.contains("NEW_CLIPS 2"), output)
        XCTAssertEqual(output.components(separatedBy: "NEW_CLIPS ").count - 1, 1, output)
        XCTAssertTrue(output.contains("LINKED_VERIFIED"), output)
        XCTAssertFalse(output.contains("ERROR"), output)
    }

    @MainActor
    func testLinkedOpenDeclinesNewClipsAndStillOpensProject() async {
        let link = ResolveProjectStore.Link(source: "/shoot", name: "Existing", database: "db", folder: [])
        var confirmations = 0
        let result = await RP.open(link: link, runner: { _ in "OPENED\nNEW_CLIPS 2" },
                                   confirmSwitch: { _,_ in XCTFail("No project switch requested"); return false },
                                   confirmAddClips: { count, name in
            XCTAssertEqual(count, 2); XCTAssertEqual(name, "Existing"); confirmations += 1; return .skip
        })
        XCTAssertFalse(result.isError)
        XCTAssertTrue(result.text.contains("Existing"))
        XCTAssertEqual(confirmations, 1)
    }

    func testLinkedMenuDeclineDoesNotImport() async throws {
        try XCTSkipUnless(ResolveDesqueeze.fuscriptURL() != nil, "Resolve Lua interpreter unavailable")
        let script = RP.script(shoots: [.init(name: "20261025", media: [clip("a")])], menu: true, linkedUpdate: true)
        let output = try await ResolveDesqueeze.fuscriptRunner()(fixture + "\nexisting=true; currentName='20261025'; os.execute=function() return 1 end\n" + script + "\nassert(imports==0 and settings==0 and rushs==0); print('DECLINED')")
        XCTAssertTrue(output.contains("DECLINED"), output)
        XCTAssertFalse(output.contains("ERROR"), output)
    }

    func testLinkedOpenReloadsSavedActiveProjectWhenResolveReturnsNil() async throws {
        try XCTSkipUnless(ResolveDesqueeze.fuscriptURL() != nil, "Resolve Lua interpreter unavailable")
        let link = ResolveProjectStore.Link(source: "/shoot", name: "20261025", database: "Disk||Local", folder: ["Work"])
        let setup = """
        existing=true; currentName='20261025'
        local pm=resolve:GetProjectManager()
        local project=pm:GetCurrentProject()
        local saved,closed,loads=false,false,0
        local linkedFolder=false
        pm.GetCurrentDatabase=function() return {DbType='Disk',DbName='Local'} end
        pm.GotoRootFolder=function() linkedFolder=false; return true end
        pm.OpenFolder=function(self,name) assert(name=='Work'); linkedFolder=true; return true end
        pm.SaveProject=function() saved=true; return true end
        pm.LoadProject=function(self,name)
          loads=loads+1
          assert(linkedFolder, 'must restore linked folder after closing the active project')
          if currentName==name then return nil end
          assert(saved and closed); currentName=name; return project
        end
        pm.CloseProject=function(self,p)
          assert(saved and p==project, 'must save before closing the active project')
          closed=true; currentName=nil; linkedFolder=false; return true
        end
        """
        let output = try await ResolveDesqueeze.fuscriptRunner()(fixture + "\n" + setup + "\n" +
            RP.openScript(link: link, approvedCurrent: link.name) +
            "\nassert(LINK_OPENED and saved and closed and loads==2); print('ACTIVE_PROJECT_OPENED')")
        XCTAssertTrue(output.contains("ACTIVE_PROJECT_OPENED"), output)
        XCTAssertFalse(output.contains("ERROR"), output)
    }

    func testLinkedOpenRetryStopsOnSaveOrCloseFailure() async throws {
        try XCTSkipUnless(ResolveDesqueeze.fuscriptURL() != nil, "Resolve Lua interpreter unavailable")
        let link = ResolveProjectStore.Link(source: "/shoot", name: "20261025", database: "Disk||Local", folder: [])
        for failure in ["save", "close", "otherProject"] {
            let setup = """
            existing=true; currentName='20261025'
            local failure='\(failure)'
            if failure=='otherProject' then currentName='Other' end
            local pm=resolve:GetProjectManager()
            local originalName=currentName
            local loads,closes=0,0
            pm.GetCurrentDatabase=function() return {DbType='Disk',DbName='Local'} end
            pm.GotoRootFolder=function() return true end
            pm.SaveProject=function() return failure~='save' end
            pm.LoadProject=function() loads=loads+1; return nil end
            pm.CloseProject=function() closes=closes+1; return false end
            """
            let output = try await ResolveDesqueeze.fuscriptRunner()(fixture + "\n" + setup + "\n" +
                RP.openScript(link: link, approvedCurrent: failure == "otherProject" ? "Other" : link.name) + """

                assert(not LINK_OPENED and currentName==originalName)
                if failure=='save' then assert(loads==0 and closes==0)
                elseif failure=='close' then assert(loads==1 and closes==1)
                else assert(loads==1 and closes==0) end
                print('CURRENT_WORK_PRESERVED')
                """)
            XCTAssertTrue(output.contains("CURRENT_WORK_PRESERVED"), output)
            XCTAssertTrue(output.contains("ERROR"), output)
        }
    }

    func testFrameRateChoiceSuggestsMajorityAndOffersSlowMotionTargets() {
        let choice = RP.frameRateChoice(detected: [48, 48.0004, 25, 47.9996, 36])
        XCTAssertEqual(choice.suggested, 24, "a 48 fps majority defaults to a 24 fps slow-motion timeline")
        XCTAssertEqual(choice.options, [23.976, 24, 25, 36, 48])
        XCTAssertEqual(choice.highSpeedRates, [36, 48])
        let regular = RP.frameRateChoice(detected: [25, 24, 24])
        XCTAssertEqual(regular.suggested, 24)
        XCTAssertEqual(regular.options, [23.976, 24, 25])
        XCTAssertTrue(regular.highSpeedRates.isEmpty)
        XCTAssertEqual(RP.frameRateChoice(detected: []).suggested, 25)
    }

    func testHighSpeedMajorityDefaultsToMatchingDeliveryRate() {
        XCTAssertEqual(RP.defaultTimelineRate(forMajority: 48.001), 24)
        XCTAssertEqual(RP.defaultTimelineRate(forMajority: 47.952), 23.976)
        XCTAssertEqual(RP.defaultTimelineRate(forMajority: 50), 25)
        XCTAssertEqual(RP.defaultTimelineRate(forMajority: 36), 24)
        XCTAssertEqual(RP.defaultTimelineRate(forMajority: 25), 25)
        XCTAssertEqual(RP.defaultTimelineRate(forMajority: 30), 30)
        XCTAssertEqual(RP.format([clip("a", fps: 48.001), clip("b", fps: 48.001), clip("c", fps: 25)])?.fps, 24)
    }

    func testHighSpeedThresholdLeavesNearCadencesAtRealTime() {
        XCTAssertTrue(RP.isHighSpeed(36, timeline: 25))
        XCTAssertTrue(RP.isHighSpeed(48, timeline: 23.976))
        XCTAssertFalse(RP.isHighSpeed(30, timeline: 24))
        XCTAssertFalse(RP.isHighSpeed(25, timeline: 24))
    }

    func testScriptUsesChosenRateAndReportsSlowMotionInsteadOfCadenceWarning() {
        let shoot = RP.ShootMedia(name: "s", media: [clip("a", fps: 48), clip("b", fps: 48), clip("c", fps: 25), clip("d", fps: 30)])
        let slow = RP.script(shoots: [shoot], frameRate: 25)
        XCTAssertTrue(slow.contains("fps=25.0,clips="), slow)
        XCTAssertTrue(slow.contains("local SLOW_MOTION = true"))
        XCTAssertTrue(slow.contains("fps=48.0,width="))
        XCTAssertFalse(slow.contains("source 48"))
        XCTAssertTrue(slow.contains("source 30"))
        let real = RP.script(shoots: [shoot], frameRate: 25, slowMotion: false)
        XCTAssertTrue(real.contains("local SLOW_MOTION = false"))
        XCTAssertTrue(real.contains("source 48"))
    }

    func testHighSpeedClipsAreConformedToTimelineRateBeforeUse() async throws {
        try XCTSkipUnless(ResolveDesqueeze.fuscriptURL() != nil, "Resolve Lua interpreter unavailable")
        let setup = """
        existing=true; currentName='20261025'
        local project=resolve:GetProjectManager():GetCurrentProject()
        project.GetSetting=function(self,k) if k=='timelineFrameRate' then return '25' end end
        local pool=project:GetMediaPool(); local importMedia=pool.ImportMedia
        conformed={}
        pool.ImportMedia=function(self,list)
          local imported=importMedia(self,list); local x=imported[1]
          local fps=x:GetClipProperty('File Path'):match('/a/') and '48' or '25'
          local path=x:GetClipProperty('File Path')
          x.GetClipProperty=function(_,k) if k=='FPS' then return fps elseif k=='File Path' then return path end return '' end
          x.SetClipProperty=function(_,k,v) if k=='FPS' then fps=v; conformed[#conformed+1]=path end; return true end
          return imported
        end
        """
        let script = RP.script(shoots: [.init(name: "20261025", media: [clip("a", factor: 1, fps: 48), clip("b", factor: 1)])],
                               linkedUpdate: true, approvedNewClips: true)
        let output = try await ResolveDesqueeze.fuscriptRunner()(fixture + "\n" + setup + "\n" + script +
            "\nassert(#conformed==1 and conformed[1]:match('/a/')); print('CONFORMED')")
        XCTAssertTrue(output.contains("CONFORMED"), output)
        XCTAssertTrue(output.contains("a: slow motion 48 → 25 fps (52%)"), output)
    }

    func testLinkedOpenScriptLoadsExactProjectBeforeImporting() async throws {
        try XCTSkipUnless(ResolveDesqueeze.fuscriptURL() != nil, "Resolve Lua interpreter unavailable")
        let link = ResolveProjectStore.Link(source: "/shoot", name: "20261025", database: "Disk||Local", folder: ["Work"])
        let setup = """
        existing=true; currentName='20261025'
        local pm=resolve:GetProjectManager()
        pm.GetCurrentDatabase=function() return {DbType='Disk',DbName='Local'} end
        pm.GotoRootFolder=function() return true end
        pm.OpenFolder=function(self,name) assert(name=='Work'); return true end
        """
        let script = RP.openScript(link: link, approvedCurrent: link.name,
                                   shoots: [.init(name: "folder", media: [clip("a")])], approvedNewClips: true)
        let output = try await ResolveDesqueeze.fuscriptRunner()(fixture + "\n" + setup + "\n" + script + "\nassert(imports==2 and sizingAppliedCount==1 and rushs==0); print('OPEN_IMPORT_VERIFIED')")
        XCTAssertTrue(output.contains("OPEN_IMPORT_VERIFIED"), output)
        XCTAssertTrue(output.contains("imported=1"), output)
        XCTAssertFalse(output.contains("ERROR"), output)
    }

    func testLinkedTimelineOptionAppendsOnlyNewClipsWithProcessing() async throws {
        try XCTSkipUnless(ResolveDesqueeze.fuscriptURL() != nil, "Resolve Lua interpreter unavailable")
        let create = RP.script(shoots: [.init(name: "20261025", media: [clip("a")])])
        let setup = """
        existing=true
        local p=resolve:GetProjectManager():GetCurrentProject()
        local timeline=p:GetTimelineByIndex(1)
        timeline.GetName=function() return 'All shots' end
        p.GetTimelineCount=function() return 1 end
        p.GetTimelineByIndex=function() return timeline end
        """
        let add = RP.script(shoots: [.init(name: "20261025", media: [clip("a"),clip("b")])],
                            linkedUpdate: true, approvedNewClips: true, appendToAllShots: true)
        let output = try await ResolveDesqueeze.fuscriptRunner()(fixture + "\n" + create + "\n" + setup + "\n" + add +
            "\nassert(appended==2 and gyroCopied==2 and sizingAppliedCount==2 and imports==4); print('APPEND_VERIFIED')")
        XCTAssertTrue(output.contains("APPEND_VERIFIED"), output)
        XCTAssertTrue(output.contains("imported=1 already=1"), output)
        XCTAssertFalse(output.contains("ERROR"), output)
    }

    func testLinkedAppendVerifiesPluginRatherThanTrustingCopyReturnValue() async throws {
        try XCTSkipUnless(ResolveDesqueeze.fuscriptURL() != nil, "Resolve Lua interpreter unavailable")
        for mode in ["copyRefused", "copyDidNothing", "appliedWithoutReturn"] {
            let create = RP.script(shoots: [.init(name: "20261025", media: [clip("a")])])
            let setup = """
            existing=true
            local p=resolve:GetProjectManager():GetCurrentProject()
            local timeline=p:GetTimelineByIndex(1)
            timeline.GetName=function() return 'All shots' end
            p.GetTimelineCount=function() return 1 end
            p.GetTimelineByIndex=function() return timeline end
            local source=timeline:GetItemListInTrack('video',1)[1]
            source.CopyGrades=function(self,items)
              if '\(mode)'=='copyRefused' then return false end
              if '\(mode)'=='copyDidNothing' then return true end
              for _,item in ipairs(items) do item.gyro=true end
            end
            """
            let add = RP.script(shoots: [.init(name: "20261025", media: [clip("a"),clip("b")])],
                                linkedUpdate: true, approvedNewClips: true, appendToAllShots: true)
            let output = try await ResolveDesqueeze.fuscriptRunner()(fixture + "\n" + create + "\n" + setup + "\n" + add)
            if mode == "appliedWithoutReturn" {
                XCTAssertTrue(output.contains("imported=1 already=1 failed=0"), output)
            } else {
                XCTAssertTrue(output.contains("imported=1 already=1 failed=1"), output)
                XCTAssertTrue(output.contains("Gyroflow(NiYien) node could not be applied"), output)
            }
        }
    }

    func testLinkedTimelineOptionFailsBeforeImportWhenTargetIsMissing() async throws {
        try XCTSkipUnless(ResolveDesqueeze.fuscriptURL() != nil, "Resolve Lua interpreter unavailable")
        let setup = """
        existing=true; currentName='20261025'
        resolve:GetProjectManager():GetCurrentProject().GetTimelineCount=function() return 0 end
        """
        let script = RP.script(shoots: [.init(name: "20261025", media: [clip("a")])],
                               linkedUpdate: true, approvedNewClips: true, appendToAllShots: true)
        let output = try await ResolveDesqueeze.fuscriptRunner()(fixture + "\n" + setup + "\n" + script +
            "\nassert(imports==0); print('NO_IMPORT')")
        XCTAssertTrue(output.contains("All shots timeline not found"), output)
        XCTAssertTrue(output.contains("NO_IMPORT"), output)
    }

    func testLinkedAppendStopsBeforeImportWhenGyroflowModelIsMissing() async throws {
        try XCTSkipUnless(ResolveDesqueeze.fuscriptURL() != nil, "Resolve Lua interpreter unavailable")
        for groupExists in [true, false] {
            let setup = """
            existing=true; currentName='20261025'
            local p=resolve:GetProjectManager():GetCurrentProject()
            local target=p:GetTimelineByIndex(1)
            target.GetName=function() return 'All shots' end
            p.GetTimelineCount=function() return 1 end
            p.GetTimelineByIndex=function() return target end
            p.GetColorGroupsList=function() return \(groupExists ? "{colorGroupFixture}" : "{}") end
            p.AddColorGroup=function(self,name) assert(name=='All'); return colorGroupFixture end
            function verifyAllGroup()
              local clips=target:GetItemListInTrack('video',1)
              assert(#clips==0 and imports==0, 'no unprocessed clips may be appended')
              print('ALL_GROUP_VERIFIED')
            end
            """
            let script = RP.script(shoots: [.init(name: "20261025", media: [clip("a")])],
                                   linkedUpdate: true, approvedNewClips: true, appendToAllShots: true)
            let output = try await ResolveDesqueeze.fuscriptRunner()(fixture + "\n" + setup + "\n" + script + "\nverifyAllGroup()")
            XCTAssertTrue(output.contains("ALL_GROUP_VERIFIED"), output)
            XCTAssertTrue(output.contains("All shots has no Gyroflow(NiYien) model"), output)
            XCTAssertTrue(output.contains("ERROR"), output)
        }
    }

    func testDiscoveryReportsEveryClipIncludingUnreadableOnes() {
        let clips = ["missing-a", "missing-b"].map { Clip(name: $0, files: [], bytes: 0) }
        let shoot = Shoot(name: "Test", folder: URL(fileURLWithPath: "/missing"), volumeName: "Test", clips: clips)
        var counts: [Int] = [], names: [String] = []
        let discovered = RP.discover(shoot, mount: URL(fileURLWithPath: "/missing-mount"), corrections: [:]) { done, total, name in
            XCTAssertEqual(total, 2)
            counts.append(done); names.append(name)
        }
        XCTAssertEqual(counts, [0, 1, 1, 2])
        XCTAssertEqual(names, ["missing-a", "missing-a", "missing-b", "missing-b"])
        XCTAssertEqual(discovered.warnings, ["missing-a", "missing-b"])
    }

    func testOpeningAndMediaCheckHaveDistinctProgressStages() {
        let opening = RP.Progress.parse("PROGRESS opening")
        let checking = RP.Progress.parse("PROGRESS opened")
        XCTAssertNotNil(opening)
        XCTAssertNotNil(checking)
        XCTAssertNotEqual(opening?.task, checking?.task)
    }

    func testProgressTracksClipsAndReservesCompletionForFinalSave() {
        let half = RP.Progress.parse("PROGRESS 50/100 A clip with spaces")
        XCTAssertEqual(half?.fraction ?? -1, 0.5, accuracy: 0.001)
        XCTAssertTrue(half?.task.contains("50/100") == true)
        XCTAssertTrue(half?.task.contains("A clip with spaces") == true)
        XCTAssertEqual(RP.Progress.parse("PROGRESS 100/100 last")?.fraction ?? -1, 0.95, accuracy: 0.001)
        XCTAssertEqual(RP.Progress.parse("PROGRESS saving")?.fraction, 0.95)
        XCTAssertEqual(RP.Progress.parse("PROGRESS done")?.fraction, 1)
        XCTAssertNil(RP.Progress.parse("PROGRESS 0/0"))
        XCTAssertNil(RP.Progress.parse("PROGRESS 101/100 invalid"))
        XCTAssertNil(RP.Progress.parse("WARNING some warning"))
    }

    func testMajorityResolutionAndCadence() throws {
        let media = [clip("a"), clip("b"), clip("c", width: 1736, height: 2178),
                     clip("d", width: 1920, height: 1080, factor: 1, fps: 24)]
        let format = try XCTUnwrap(RP.format(media))
        XCTAssertEqual(format.width, 4800)
        XCTAssertEqual(format.height, 2008)
        XCTAssertEqual(format.fps, 25)
        XCTAssertEqual(format.differentFPS, ["d"])
        XCTAssertNil(RP.format([]))
        XCTAssertEqual(RP.uhdZoom(clip("a")), 0.7437037, accuracy: 0.000001)
        XCTAssertEqual(RP.uhdZoom(clip("s", width: 1920, height: 1080, factor: 1)), 1)
    }
    func testResolutionTieUsesLargestAndFive4KBeatTwo5K() throws {
        let four = (0..<5).map { clip("a\($0)") }
        let five = (0..<2).map { clip("b\($0)", width: 1736, height: 2178) }
        XCTAssertEqual(RP.format(four + five)?.width, 4800)
        XCTAssertEqual(RP.format([four[0], five[0]])?.width, 5208)
    }
    @MainActor
    func testUndiscoverableShootIsReportedAlongsideValidShoot() async {
        let outcome = await RP.execute(shoots: [.init(name: "missing", media: [], warnings: ["A"]), .init(name: "valid", media: [clip("b")])], runner: { _ in
            "PROJECT imported=1 already=0 failed=0 missing=0 studio=1"
        }, confirmSwitch: { _,_ in false })
        if case let .report(imported, _, failed, _, _, warnings) = outcome {
            XCTAssertEqual(imported, 1); XCTAssertEqual(failed, 1)
            XCTAssertTrue(warnings.contains(where: { $0.contains("missing") && $0.contains("A") }))
        } else { XCTFail() }
    }
    func testSequenceDiscoveryUsesExplicitBoundsAndIgnoresSidecars() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for name in ["A_000003.dng", "A_000004.dng", "A.wav", "_PREVIEW.gif", "A.log", "A.gyroflow"] {
            try Data().write(to: root.appendingPathComponent(name))
        }
        let seq = try XCTUnwrap(RP.sequence(in: root))
        XCTAssertEqual(seq.first, 3); XCTAssertEqual(seq.last, 4)
        XCTAssertEqual(seq.pattern, root.path + "/A_%06d.dng")
        XCTAssertEqual(seq.wav, root.path + "/A.wav")
    }
    func testScriptCreatesProjectImportsPairsAndSecondRunLeavesExistingUntouched() async throws {
        try XCTSkipUnless(ResolveDesqueeze.fuscriptURL() != nil, "Resolve Lua interpreter unavailable")
        let script = RP.script(shoots: [.init(name: "20261025", media: [clip("a"), clip("b")])])
        let output = try await ResolveDesqueeze.fuscriptRunner()(fixture + "\n" + script + "\n" + "existing = true\n" + script + "\nassert(imports == 4 and syncs == 2 and settings == 11 and presets == 0)")
        XCTAssertFalse(output.contains("ERROR"), output)
        XCTAssertTrue(output.contains("imported=2"), output)
        XCTAssertTrue(output.contains("already=2"), output)
    }
    func testSwitchRequiresConsentBeforeAnyMutation() async throws {
        try XCTSkipUnless(ResolveDesqueeze.fuscriptURL() != nil, "Resolve Lua interpreter unavailable")
        let output = try await ResolveDesqueeze.fuscriptRunner()(fixture + "\ncurrentName = 'Personal'\n" + RP.script(shoots: [.init(name: "20261025", media: [clip("a")])]))
        XCTAssertTrue(output.contains("SWITCH Personal"), output)
        XCTAssertFalse(output.contains("ERROR"), output)
        XCTAssertFalse(output.contains("imported=1"), output)
    }
    func testEmptyStartupProjectDoesNotRequireSavingOrConfirmation() async throws {
        try XCTSkipUnless(ResolveDesqueeze.fuscriptURL() != nil, "Resolve Lua interpreter unavailable")
        for name in ["Untitled Project", "Untitled", "Sans titre", "Projet sans titre"] {
            let setup = """
            currentName='\(name)'
            local pm=resolve:GetProjectManager()
            local p=pm:GetCurrentProject()
            p.GetTimelineCount=function() return 0 end
            local save=pm.SaveProject
            pm.SaveProject=function(self)
              assert(currentName~='\(name)', 'Must not save the empty startup project')
              return save(self)
            end
            """
            let output = try await ResolveDesqueeze.fuscriptRunner()(fixture + "\n" + setup + "\n" + RP.script(shoots: [.init(name: "20261025", media: [clip("a")])]))
            XCTAssertFalse(output.contains("ERROR"), output)
            XCTAssertFalse(output.contains("SWITCH"), output)
            XCTAssertTrue(output.contains("imported=1"), output)
        }
    }

    func testUntitledProjectWithWorkOrSavedInLibraryStillRequiresConsent() async throws {
        try XCTSkipUnless(ResolveDesqueeze.fuscriptURL() != nil, "Resolve Lua interpreter unavailable")
        let conditions = [
            "p.GetTimelineCount=function() return 1 end",
            "pool:ImportMedia({'/personal/a.mov'})",
            "pool:GetRootFolder().GetSubFolderList=function() return {{GetClipList=function() return {{}} end, GetSubFolderList=function() return {} end}} end",
            "pm.GetProjectListInCurrentFolder=function() return {'Untitled Project'} end",
            "p.GetTimelineCount=function() error('API unavailable') end",
        ]
        for condition in conditions {
            let setup = """
            currentName='Untitled Project'
            local pm=resolve:GetProjectManager()
            local p=pm:GetCurrentProject()
            local pool=p:GetMediaPool()
            p.GetTimelineCount=function() return 0 end
            pm.SaveProject=function() error('No permission to save yet') end
            \(condition)
            """
            let output = try await ResolveDesqueeze.fuscriptRunner()(fixture + "\n" + setup + "\n" + RP.script(shoots: [.init(name: "20261025", media: [clip("a")])]))
            XCTAssertTrue(output.contains("SWITCH Untitled Project"), output)
            XCTAssertFalse(output.contains("ERROR"), output)
        }
    }

    func testSaveFailureForRealProjectStillCancelsSwitch() async throws {
        try XCTSkipUnless(ResolveDesqueeze.fuscriptURL() != nil, "Resolve Lua interpreter unavailable")
        let setup = """
        currentName='Personal'
        resolve:GetProjectManager().SaveProject=function() return false end
        """
        let output = try await ResolveDesqueeze.fuscriptRunner()(fixture + "\n" + setup + "\n" + RP.script(shoots: [.init(name: "20261025", media: [clip("a")])], approvedCurrent: "Personal"))
        XCTAssertTrue(output.contains("Could not save current project; switch cancelled"), output)
        XCTAssertFalse(output.contains("imported=1"), output)
    }

    func testFreeCreatesUHDAndZoomedRushsOnlyOnCreation() async throws {
        try XCTSkipUnless(ResolveDesqueeze.fuscriptURL() != nil, "Resolve Lua interpreter unavailable")
        let output = try await ResolveDesqueeze.fuscriptRunner()(fixture + "\nstudio = false\n" + RP.script(shoots: [.init(name: "20261025", media: [clip("a")])]) + "\nassert(zoom > 0.743 and zoom < 0.745 and rushs == 1)")
        XCTAssertFalse(output.contains("ERROR"), output)
        XCTAssertTrue(output.contains("imported=1"), output)
    }
    func testPartialImportFailureDoesNotStopFollowingClipAndMissingPresetIsReported() async throws {
        try XCTSkipUnless(ResolveDesqueeze.fuscriptURL() != nil, "Resolve Lua interpreter unavailable")
        let setup = """
        local p=resolve:GetProjectManager():CreateProject('20261025')
        local pool=p:GetMediaPool()
        local original=pool.ImportMedia
        pool.ImportMedia=function(self,list)
          if type(list[1])=='table' and list[1].FilePath:find('/a/',1,true) then return {} end
          return original(self,list)
        end
        currentName=nil
        p.SetPreset=function() return false end
        p.SetSetting=function() return true end
        """
        let output = try await ResolveDesqueeze.fuscriptRunner()(fixture + "\n" + setup + "\n" + RP.script(shoots: [.init(name: "20261025", media: [clip("a"), clip("b")])]))
        XCTAssertTrue(output.contains("imported=1 already=0 failed=1 missing=0"), output)
        XCTAssertFalse(output.contains("ERROR"), output)
    }
    func testLargeProjectCheckpointsAndContinuesAfterBadRush() async throws {
        try XCTSkipUnless(ResolveDesqueeze.fuscriptURL() != nil)
        let setup = """
        local pm=resolve:GetProjectManager()
        local saves=0
        local originalSave=pm.SaveProject
        pm.SaveProject=function(self) saves=saves+1; return originalSave(self) end
        local p=pm:CreateProject('20261025')
        local pool=p:GetMediaPool()
        local originalImport=pool.ImportMedia
        pool.ImportMedia=function(self,list)
          if type(list[1])=='table' and list[1].FilePath:find('/bad/',1,true) then error('Broken rush') end
          return originalImport(self,list)
        end
        currentName=nil
        function verifyCheckpoints() assert(saves>=5, 'Expected periodic saves'); print('CHECKPOINTS_OK') end
        """
        let media = (0..<100).map { clip("clip\($0)") } + [clip("bad"), clip("last")]
        let output = try await ResolveDesqueeze.fuscriptRunner()(fixture + "\n" + setup + "\n" + RP.script(shoots: [.init(name: "20261025", media: media)]) + "\nverifyCheckpoints()")
        XCTAssertTrue(output.contains("imported=101 already=0 failed=1"), output)
        XCTAssertTrue(output.contains("CHECKPOINTS_OK"), output)
        XCTAssertTrue(output.contains("PROGRESS 102/102"), output)
    }

    func testGyroProgressCountsPendingAndRunningAsUnfinished() {
        let progress = GyroProgress(states: [.pending, .running, .existing, .noLog, .failed("x"), .synced(r2: 1, log: "a", offsetMs: 0)])
        XCTAssertTrue(progress.isActive)
        XCTAssertEqual(progress.completed, 4)
        XCTAssertEqual(progress.total, 6)
        XCTAssertFalse(GyroProgress(states: []).isActive)
    }
    func testProtocolRejectsGarbageAndPreservesSwitchName() {
        XCTAssertEqual(RP.parse("banner\nSWITCH My project\n"), .switchProject("My project"))
        XCTAssertEqual(RP.parse("NO_RESOLVE"), .unavailable)
        if case .failed = RP.parse("PROJECT imported=oops") {} else { XCTFail() }
    }
    @MainActor
    func testExecutionWaitsForConnectionAndAsksBeforeSwitching() async {
        let outputs = Locked<[String]>(["NO_RESOLVE", "SWITCH Personal", "PROJECT imported=1 already=0 failed=0 missing=0 studio=1"])
        let scripts = Locked<[String]>([])
        let outcome = await RP.execute(shoots: [.init(name: "shoot", media: [clip("a")])], runner: { script in
            scripts.set(scripts.get() + [script])
            var queue = outputs.get(); let out = queue.removeFirst(); outputs.set(queue); return out
        }, confirmSwitch: { current, target in
            XCTAssertEqual(current, "Personal"); XCTAssertEqual(target, "shoot"); return true
        }, connectionAttempts: 2, retryDelay: .zero)
        XCTAssertEqual(outcome, .report(imported: 1, already: 0, failed: 0, missing: 0, studio: true, warnings: []))
        XCTAssertEqual(scripts.get().count, 3)
    }
    @MainActor
    func testDecliningSwitchStopsExecution() async {
        let calls = Locked<Int>(0)
        let result = await RP.execute(shoots: [.init(name: "shoot", media: [clip("a")])], runner: { _ in
            calls.set(calls.get() + 1); return "SWITCH Personal"
        }, confirmSwitch: { _, _ in false }, retryDelay: .zero)
        XCTAssertEqual(result, .cancelled)
        XCTAssertEqual(calls.get(), 1)
    }
    @MainActor
    func testConnectionProbeStopsAtLimitWithoutPreparingProjects() async {
        let calls = Locked<Int>(0)
        let connected = await RP.waitForConnection(runner: { _ in calls.set(calls.get() + 1); return "NO_RESOLVE" }, attempts: 2, retryDelay: .zero)
        XCTAssertFalse(connected)
        XCTAssertEqual(calls.get(), 2)
    }
    func testDefaultNamedUserPresetIsPreserved() async throws {
        try XCTSkipUnless(ResolveDesqueeze.fuscriptURL() != nil, "Resolve Lua interpreter unavailable")
        let setup = """
        local p=resolve:GetProjectManager():CreateProject('20261025')
        local pool=p:GetMediaPool()
        local original=pool.ImportMedia
        pool.ImportMedia=function(self,list)
          local out=original(self,list)
          if type(list[1])=='table' then
            out[1].GetClipProperty=function(self,k) if k=='Input Sizing Preset' then return 'Default' else return list[1].FilePath end end
            out[1].SetClipProperty=function() error('User sizing must be preserved') end
          end
          return out
        end
        currentName=nil
        """
        let output = try await ResolveDesqueeze.fuscriptRunner()(fixture + "\n" + setup + "\n" + RP.script(shoots: [.init(name: "20261025", media: [clip("a")])]))
        XCTAssertTrue(output.contains("failed=0"), output)
        XCTAssertFalse(output.contains("ERROR"), output)
    }
    func testDiscoveryUsesMountCorrectionAndReadsFormatWithoutRTCI() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let mlv = root.appendingPathComponent("A.MLV")
        var data = SyntheticMLV.data(sampling: (1,0,1,0), size: (1600,2008))
        data.replaceSubrange(44..<52, with: [25,0,0,0,1,0,0,0])
        try data.write(to: mlv)
        let mount = root.appendingPathComponent("mount")
        let directory = mount.appendingPathComponent("AMLV_1_2026-10-25_0001_C0000")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data().write(to: directory.appendingPathComponent("A_000000.dng"))
        let shoot = Shoot(name: "S", folder: root, volumeName: "", clips: [.init(name: "A", files: [mlv], bytes: 0)])
        let result = RP.discover(shoot, mount: mount, corrections: ["A.MLV": 3])
        XCTAssertEqual(result.media.count, 1)
        XCTAssertEqual(result.media.first?.factor, 3)
        XCTAssertEqual(RP.format(result.media)?.width, 4800)
        XCTAssertEqual(result.media.first?.fps, 25)
        XCTAssertNil(result.media.first?.wav)
    }
    func testMixedAspectAnamorphicUsesSizingThatFitsNativeTimeline() throws {
        let source = clip("wide", width: 1920, height: 1080)
        let format = try XCTUnwrap(RP.format([clip("a"),clip("b"),source]))
        let sizing = RP.sizing(for: source, format: format)
        XCTAssertNotEqual(sizing.name, "mlv2Resolve 1x3")
        let rawFit = min(4800.0 / 1920, 2008.0 / 1080)
        XCTAssertEqual(1920 * rawFit * 3 * sizing.zoom, 4800, accuracy: 0.01)
        XCTAssertLessThanOrEqual(1080 * rawFit * sizing.zoom, 2008)
        XCTAssertEqual(RP.sizing(for: clip("b", width: 1736, height: 2178), format: format).name, "mlv2Resolve 1x3")
    }
    func testStudioAppliesFitVariantToDifferentAspectClip() async throws {
        try XCTSkipUnless(ResolveDesqueeze.fuscriptURL() != nil, "Resolve Lua interpreter unavailable")
        let setup = """
        local p=resolve:GetProjectManager():CreateProject('20261025')
        local pool=p:GetMediaPool(); local original=pool.ImportMedia
        pool.ImportMedia=function(self,list)
          local out=original(self,list)
          if type(list[1])=='table' and list[1].FilePath:find('/wide/',1,true) then
            out[1].SetClipProperty=function(self,k,v)
              assert(k=='Input Sizing Preset' and v=='mlv2Resolve 1x3 Fit 4800x2008 1920x1080'); fitApplied=true; return true
            end
          end
          return out
        end
        currentName=nil
        """
        let output = try await ResolveDesqueeze.fuscriptRunner()(fixture + "\n" + setup + "\n" + RP.script(shoots: [.init(name: "20261025", media: [clip("a"),clip("b"),clip("wide",width: 1920,height: 1080)])]) + "\nassert(fitApplied)")
        XCTAssertFalse(output.contains("ERROR"), output)
        XCTAssertTrue(output.contains("imported=3 already=0 failed=0"), output)
    }
    func testNewClipsFitExistingTimelineAfterMajorityChanges() async throws {
        try XCTSkipUnless(ResolveDesqueeze.fuscriptURL() != nil, "Resolve Lua interpreter unavailable")
        let setup = """
        local p=resolve:GetProjectManager():CreateProject('20261025')
        existing=true
        p.GetSetting=function(self,k) if k=='timelineResolutionWidth' then return '4800' else return '2008' end end
        local pool=p:GetMediaPool(); local original=pool.ImportMedia
        pool.ImportMedia=function(self,list)
          local out=original(self,list)
          if type(list[1])=='table' and list[1].FilePath:find('/wide',1,true) then
            out[1].SetClipProperty=function(self,k,v)
              assert(v=='mlv2Resolve 1x3 Fit 4800x2008 1920x1080'); return true
            end
          end
          return out
        end
        """
        let media = [clip("a"),clip("wide1",width:1920,height:1080),clip("wide2",width:1920,height:1080)]
        let output = try await ResolveDesqueeze.fuscriptRunner()(fixture + "\n" + setup + "\n" + RP.script(shoots: [.init(name: "20261025", media: media)]))
        XCTAssertTrue(output.contains("imported=3 already=0 failed=0"), output)
        XCTAssertFalse(output.contains("ERROR"), output)
        let presets = RP.sizingPresets(shoots: [.init(name:"20261025", media:media)])
        XCTAssertTrue(presets.contains { $0.name == "mlv2Resolve 1x3 Fit 4800x2008 1920x1080" })
    }
    // Strict Resolve boundary double. All project/media mutations must follow the spec's arguments and order.
    let fixture = """
    existing=false; studio=true; currentName=nil; imports=0; syncs=0; settings=0; presets=0; rushs=0; zoom=0
    local items={}
    local modelMedia={}
    local timelineClips={}
    colorPostCount=1
    colorGroupFixture={GetName=function() return 'All' end,
      GetPreClipNodeGraph=function() return {GetNumNodes=function() return 1 end,SetNodeEnabled=function(self,n,on) assert(n==1 and on); return true end} end,
      GetPostClipNodeGraph=function() return {GetNumNodes=function() return colorPostCount end,SetNodeEnabled=function(self,n,on) assert(on); return true end,
        SetLUT=function(self,n,path) assert(n==2); selectedLUT=path; return true end,GetLUT=function() return selectedLUT end} end}
    local function item(path)
      return {GetClipProperty=function(self,k) if k=='File Path' then return path else return '' end end,
              SetClipProperty=function(self,k,v) assert(k=='Input Sizing Preset' and v=='mlv2Resolve 1x3'); sizingAppliedCount=(sizingAppliedCount or 0)+1; return true end}
    end
    local root={GetClipList=function() return items end, GetSubFolderList=function() return {__flags=256} end}
    local pool={GetRootFolder=function() return root end, SetCurrentFolder=function() return true end,
      ImportMedia=function(self, list)
        imports=imports+1
        local info=list[1]
        local p=type(info)=='table' and info.FilePath or info
        if type(info)=='table' then assert(info.StartIndex==0 and info.EndIndex==99 and p:match('%%06d.dng$')) end
        local x=item(p); table.insert(items,x); return {x}
      end,
      AutoSyncAudio=function(self,pair,opts) assert(#pair==2 and opts[1]==0 and opts[2]==true); syncs=syncs+1; return true end,
      ImportTimelineFromFile=function(self,path,options)
        if path:match('resolve%-color%-') then
          colorPostCount=path:find('kodak2383',1,true) and 2 or 1
          return {GetItemListInTrack=function() return {{
            GetMediaPoolItem=function() return modelMedia end,
            GetColorGroup=function() return colorGroupFixture end,
            GetNodeGraph=function() return {GetNumNodes=function() return 1 end,GetToolsInNode=function() return {'OFX: Gyroflow(Niyien)'} end} end,
            CopyGrades=function(self,targets) gyroCopied=(gyroCopied or 0)+#targets; for _,t in ipairs(targets) do t.gyro=true end; return true end
          }} end}
        end
        assert(path:match('resolve%-timeline%-empty.drt$') and options.timelineName=='All shots'); rushs=rushs+1
        return {SetName=function() return true end, SetSetting=function() return true end, GetNodeGraph=function() return {
          GetNumNodes=function() return 0 end} end,GetTrackCount=function() return 1 end,GetItemListInTrack=function() return timelineClips end}
      end,
      CreateEmptyTimeline=function(self,name) assert(name=='__mlv2Resolve_format_anchor'); return {} end,
      DeleteTimelines=function() modelRemoved=true; return true end,
      DeleteClips=function(self,clips) assert(#clips==1 and clips[1]==modelMedia); modelMediaRemoved=true; return true end,
      AppendToTimeline=function(self,clips)
        appended=(appended or 0)+#clips
        local x={GetNodeGraph=function(self) return {GetNumNodes=function() return 1 end,GetToolsInNode=function() return self.gyro and {'OFX: Gyroflow(Niyien)'} or {} end} end,
          CopyGrades=function(self,targets) gyroCopied=(gyroCopied or 0)+#targets; for _,t in ipairs(targets) do t.gyro=self.gyro end; return true end,
          AssignToColorGroup=function(self,g) assert(g==colorGroupFixture); self.group=g; return true end,
          GetColorGroup=function(self) return self.group end,
          SetProperty=function(self,k,v) zoom=v; return true end}
        table.insert(timelineClips,x); return {x}
      end}
    local project={GetSetting=function() return nil end,GetName=function() return currentName end, SetPreset=function(self,n) assert(not existing and n=='mlv2Resolve'); presets=presets+1; return true end,
      SetSetting=function(self,k,v) assert(not existing); settings=settings+1; return true end,
      GetTimelineByIndex=function(self,i)
        assert(i==1); rushs=rushs+1
        return {SetName=function() return true end, SetSetting=function() return true end, GetNodeGraph=function() return {
          GetNumNodes=function() return 0 end} end,GetTrackCount=function() return 1 end,GetItemListInTrack=function() return timelineClips end}
      end,
      GetMediaPool=function() return pool end, SetCurrentTimeline=function() return true end}
    local pm={GetCurrentProject=function() if currentName then return project end end,
      GetProjectListInCurrentFolder=function() if existing then return {'20261025'} else return {} end end,
      ImportProject=function(self,path,name) assert(path:match('resolve%-project%-cst%-[0-9a-f]+.drp$')); projectModelImported=true; return true end,
      CreateProject=function(self,n) assert(not existing); currentName=n; return project end,
      LoadProject=function(self,n) currentName=n; return project end, SaveProject=function() return true end}
    resolve={GetProjectManager=function() return pm end, GetProductName=function() return studio and 'DaVinci Resolve Studio' or 'DaVinci Resolve' end,
             AUDIO_SYNC_MODE=1, AUDIO_SYNC_TIMECODE=0, AUDIO_SYNC_RETAIN_VIDEO_METADATA=2}
    """
}

extension ResolveProjectTests {
    func testProjectSettingFailureStillRemovesTemporaryModelMedia() async throws {
        try XCTSkipUnless(ResolveDesqueeze.fuscriptURL() != nil)
        let setup = """
        local p=resolve:GetProjectManager():CreateProject('20261025')
        currentName=nil
        p.SetSetting=function(self,key,value) return key~='timelineResolutionWidth' end
        """
        let out = try await ResolveDesqueeze.fuscriptRunner()(fixture + "\n" + setup + "\n" + RP.script(shoots:[.init(name:"20261025",media:[clip("a")])]) + "\nassert(modelMediaRemoved and imports==0); print('FAILURE_CLEANUP_VERIFIED')")
        XCTAssertTrue(out.contains("setting refused timelineResolutionWidth"),out)
        XCTAssertTrue(out.contains("FAILURE_CLEANUP_VERIFIED"),out)
    }
    func testModelMediaIsRemovedEvenWhenResolveImportsItAtRoot() async throws {
        try XCTSkipUnless(ResolveDesqueeze.fuscriptURL() != nil)
        let out = try await ResolveDesqueeze.fuscriptRunner()(fixture + "\n" + RP.script(shoots:[.init(name:"20261025",media:[clip("a")])]) + "\nassert(modelMediaRemoved); print('MODEL_MEDIA_REMOVED')")
        XCTAssertTrue(out.contains("MODEL_MEDIA_REMOVED"),out)
    }
    func testCadenceWarningExplainsSourceAndProjectRates() {
        let script = RP.script(shoots:[.init(name:"Film",media:[clip("a",fps:24),clip("b"),clip("c")])])
        XCTAssertTrue(script.contains("24 fps"))
        XCTAssertTrue(script.contains("25 fps"))
        XCTAssertFalse(script.contains("a (fps)"))
    }
    func testGyroflowNodeIsCopiedToEveryCreatedTimelineClipAndModelRemoved() async throws {
        try XCTSkipUnless(ResolveDesqueeze.fuscriptURL() != nil)
        let output = try await ResolveDesqueeze.fuscriptRunner()(fixture + "\n" + RP.script(shoots:[.init(name:"20261025",media:[clip("a"),clip("b")])]) + "\nassert(gyroCopied==2 and modelRemoved); print('GYROFLOW_VERIFIED')")
        XCTAssertTrue(output.contains("GYROFLOW_VERIFIED"),output)
    }
    func testMissingSizingPresetStillDesqueezesAndFitsTimelineClips() async throws {
        try XCTSkipUnless(ResolveDesqueeze.fuscriptURL() != nil)
        let setup = """
        local p=resolve:GetProjectManager():CreateProject('20261025')
        currentName=nil
        local pool=p:GetMediaPool(); local original=pool.ImportMedia
        pool.ImportMedia=function(self,list)
          local out=original(self,list)
          out[1].SetClipProperty=function() return false end
          return out
        end
        pool.AppendToTimeline=function(self,clips)
          return {{AssignToColorGroup=function() return true end,GetNodeGraph=function() return {GetNumNodes=function() return 1 end,GetToolsInNode=function() return {'OFX: Gyroflow(Niyien)'} end} end, SetProperty=function(self,k,v)
            if k=='ZoomGang' then assert(v==false); unganged=true
            elseif k=='ZoomX' then zx=v elseif k=='ZoomY' then zy=v end
            return true
          end}}
        end
        """
        let out = try await ResolveDesqueeze.fuscriptRunner()(fixture + "\n" + setup + "\n" + RP.script(shoots:[.init(name:"20261025",media:[clip("a")])], timelineSize:.hd) + "\nassert(unganged and math.abs(zx/zy-3)<0.0001 and math.abs(zy-0.7437037)<0.0001); print('DESQUEEZE_VERIFIED')")
        XCTAssertTrue(out.contains("DESQUEEZE_VERIFIED"),out)
    }
    func testProjectOwnsFormatAndExplicitOutputGammaAndTimelineInherits() async throws {
        try XCTSkipUnless(ResolveDesqueeze.fuscriptURL() != nil)
        let setup = """
        local p=resolve:GetProjectManager():CreateProject('20261025')
        currentName=nil
        projectSettings={}
        p.SetSetting=function(self,k,v) assert(k~='timelinePlaybackFrameRate','Playback is read-only'); projectSettings[k]=v; return true end
        p.GetSetting=function(self,k) if k=='timelinePlaybackFrameRate' then playbackRead=true; return '29.97' end end
        local pool=p:GetMediaPool(); local original=pool.ImportTimelineFromFile
        pool.ImportTimelineFromFile=function(self,path,opts)
          local t=original(self,path,opts)
          if path:match('resolve%-color%-') then return t end
          t.SetSetting=function(self,k,v) assert(k=='useCustomSettings' and v=='0'); inherited=true; return true end
          return t
        end
        """
        let out = try await ResolveDesqueeze.fuscriptRunner()(fixture + "\n" + setup + "\n" + RP.script(shoots:[.init(name:"20261025",media:[clip("a")])], timelineSize:.hd, frameRate:29.97) + "\nassert(inherited and projectSettings.separateColorSpaceAndGamma=='0' and projectSettings.colorSpaceTimeline=='DaVinci WG/Intermediate' and projectSettings.colorSpaceOutput=='Rec.709-A' and projectSettings.timelineFrameRate=='29.97' and playbackRead and projectSettings.timelinePlaybackFrameRate==nil and projectSettings.timelineResolutionWidth=='1920'); print('PROJECT_SETTINGS_VERIFIED')")
        XCTAssertTrue(out.contains("PROJECT_SETTINGS_VERIFIED"),out)
    }
    func testPortableTimelineIsEmptyAndReceivesFormat() async throws {
        try XCTSkipUnless(ResolveDesqueeze.fuscriptURL() != nil)
        let setup = """
        local p=resolve:GetProjectManager():CreateProject('20261025')
        currentName=nil
        local pool=p:GetMediaPool()
        local original=pool.ImportTimelineFromFile
        pool.ImportTimelineFromFile=function(self,path,options)
          if path:match('resolve%-color%-') then return original(self,path,options) end
          assert(path:match('resolve%-timeline%-empty.drt$') and options.timelineName=='My edit' and projectModelImported)
          modelImported=true
          return {SetName=function(self,name) assert(name=='My edit'); renamed=true; return true end, SetSetting=function(self,k,v) return true end,
            GetTrackCount=function() return 0 end,GetNodeGraph=function() return {GetNumNodes=function() return 0 end,
              SetNodeEnabled=function() error('Timeline nodes must stay empty') end} end}
        end
        pool.CreateEmptyTimeline=function(self,name) assert(name=='__mlv2Resolve_format_anchor'); return {} end
        """
        let out = try await ResolveDesqueeze.fuscriptRunner()(fixture + "\n" + setup + "\n" + RP.script(shoots:[.init(name:"20261025",media:[clip("a",width:1920,height:1080,factor:1)])], timelineSize:.hd, includeAllShots:false, timelineName:"My edit") + "\nassert(modelImported and renamed and statesSet==nil and zoom==0); print('TEMPLATE_VERIFIED')")
        XCTAssertFalse(out.contains("ERROR"),out)
        XCTAssertTrue(out.contains("imported=1"),out)
        XCTAssertTrue(out.contains("TEMPLATE_VERIFIED"),out)
    }
}

extension ResolveProjectTests {
    func testKodakCreationEnablesTwoGroupPostNodesAndBindsLUTOrReportsFailure() async throws {
        try XCTSkipUnless(ResolveDesqueeze.fuscriptURL() != nil)
        for available in [true, false] {
            let setup = """
            local p=resolve:GetProjectManager():CreateProject('20261025')
            currentName=nil
            local pool=p:GetMediaPool()
            colorGroupFixture.GetPostClipNodeGraph=function() return {GetNumNodes=function() return 2 end,
              SetNodeEnabled=function(self,n,on) assert(on and n>=1 and n<=2); enabled=(enabled or 0)+1; return true end,
              SetLUT=function(self,n,path) assert(n==2 and path=='Film Looks/Rec709 Kodak 2383 D60.cube'); selectedLUT=path; return \(available) end,
              GetLUT=function() return selectedLUT end} end
            """
            let out = try await ResolveDesqueeze.fuscriptRunner()(fixture + "\n" + setup + "\n" + RP.script(shoots:[.init(name:"20261025",media:[clip("a")])], includeAllShots:false, colorManagement:.kodak2383) + "\nassert(enabled==2); print('KODAK_NODES_ENABLED')")
            XCTAssertTrue(out.contains("KODAK_NODES_ENABLED"), out)
            if available {
                XCTAssertFalse(out.contains("ERROR"),out)
                XCTAssertTrue(out.contains("imported=1"),out)
            } else {
                XCTAssertTrue(out.contains("Required Resolve LUT unavailable: Film Looks/Rec709 Kodak 2383 D60.cube"),out)
            }
        }
    }

    func testKubikCreationUsesOneGroupPostNodeWithKinoLUT() async throws {
        try XCTSkipUnless(ResolveDesqueeze.fuscriptURL() != nil)
        let setup = """
        local p=resolve:GetProjectManager():CreateProject('20261025')
        currentName=nil
        nodeState={}
        colorGroupFixture.GetPostClipNodeGraph=function() return {GetNumNodes=function() return 1 end,
          SetNodeEnabled=function(self,n,on) nodeState[n]=on; return true end,
          SetLUT=function(self,n,path) assert(n==1 and path=='Kubik/KUBIK KINO_DaVinci Intermediate - DWG_to_Rec709_33x.cube'); selectedLUT=path; return true end,
          GetLUT=function() return selectedLUT end} end
        """
        let out = try await ResolveDesqueeze.fuscriptRunner()(fixture + "\n" + setup + "\n" + RP.script(shoots:[.init(name:"20261025",media:[clip("a")])], includeAllShots:false, colorManagement:.kubikKino) + "\nassert(nodeState[1]==true and nodeState[2]==nil and selectedLUT); print('KUBIK_NODES_VERIFIED')")
        XCTAssertFalse(out.contains("ERROR"),out)
        XCTAssertTrue(out.contains("KUBIK_NODES_VERIFIED"), out)
    }
}
