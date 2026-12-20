import XCTest
@testable import MLV2ResolveCore

final class ResolveColorManagementTests: XCTestCase {
    func testNewProjectUsesGroupGradesAndEmptyTimeline() {
        let script = ResolveProject.script(shoots: [])
        XCTAssertTrue(script.contains("local COLOR_POST_NODE_COUNT = 1"))
        XCTAssertTrue(script.contains("colorGroup:GetName()~='All'"))
        XCTAssertTrue(script.contains("GetPreClipNodeGraph()"))
        XCTAssertTrue(script.contains("GetPostClipNodeGraph()"))
        XCTAssertTrue(script.contains("AssignToColorGroup(colorGroup)"))
        XCTAssertTrue(script.contains("graph:GetNumNodes()~=0"))
        XCTAssertTrue(script.contains("{'separateColorSpaceAndGamma','0'}"))
        XCTAssertTrue(script.contains("{'colorSpaceTimeline','DaVinci WG/Intermediate'}"))
        XCTAssertTrue(script.contains("{'colorSpaceOutput','Rec.709-A'}"))
        XCTAssertFalse(script.contains("SetNodeEnabled(2,false)"))
    }

    func testKodakChoiceIsWrittenIntoBothDirectAndWorkspaceScripts() throws {
        for menu in [false, true] {
            let script = ResolveProject.script(shoots: [], menu: menu, colorManagement: .kodak2383)
            XCTAssertTrue(script.contains("resolve-color-kodak2383.drt"))
            XCTAssertTrue(script.contains("local COLOR_POST_NODE_COUNT = 2"))
            XCTAssertTrue(script.contains("Film Looks/Rec709 Kodak 2383 D60.cube"))
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try ResolveProject.installMenuScript(shoots: [], in: root, colorManagement: .kodak2383)
        let installed = try String(contentsOf: root.appendingPathComponent(ResolveProject.menuScriptName), encoding: .utf8)
        XCTAssertTrue(installed.contains("local COLOR_POST_NODE_COUNT = 2"))
    }

    func testKubikRequiresInstalledLUTAndReusesTwoNodeModel() {
        let kubik = ResolveColorManagement.kubikKino
        XCTAssertEqual(kubik.colorTemplateURL.lastPathComponent, "resolve-color-kubik.drt")
        XCTAssertEqual(kubik.nodeCount, 1)
        let script = ResolveProject.script(shoots: [], colorManagement: kubik)
        XCTAssertTrue(script.contains("local COLOR_POST_NODE_COUNT = 1"))
        XCTAssertTrue(script.contains("local COLOR_LUT_NODE = 1"))
        XCTAssertTrue(script.contains("Kubik/KUBIK KINO_DaVinci Intermediate - DWG_to_Rec709_33x.cube"))
        let root = URL(fileURLWithPath: "/LUT")
        XCTAssertTrue(kubik.isLUTInstalled(roots: [root]) { $0 == "/LUT/Kubik/KUBIK KINO_DaVinci Intermediate - DWG_to_Rec709_33x.cube" })
        XCTAssertFalse(kubik.isLUTInstalled(roots: [root]) { _ in false })
        XCTAssertTrue(ResolveColorManagement.kodak2383.isLUTInstalled(roots: []) { _ in false })
    }

    /// CinemaDNG decoded as P3 D60 / Linear must stay scene-linear: the DNG pre tone curve is off.
    func testProjectModelDisablesCinemaDNGPreToneCurve() throws {
        let xml = try ResolveProjectTemplate.projectXML(in: ResolveProject.projectTemplateURL)
        let key = "DNGIsApplyToneCurve".data(using: .utf16BigEndian)!.map { String(format: "%02x", $0) }.joined()
        let prefix = String(format: "%08x", key.count / 2) + key + "00000001" + "00"
        XCTAssertTrue(xml.contains(prefix + "00"), "pre tone curve must be disabled")
        XCTAssertFalse(xml.contains(prefix + "01"))
    }
}
