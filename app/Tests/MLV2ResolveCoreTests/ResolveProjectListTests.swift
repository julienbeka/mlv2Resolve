// SPDX-License-Identifier: GPL-3.0-or-later
import XCTest
@testable import MLV2ResolveCore

final class ResolveProjectListTests: XCTestCase {
    private func hex(_ s: String) -> String { s.utf8.map { String(format: "%02x", $0) }.joined() }

    func testParsesProjectsWithFoldersAndCurrent() {
        let db = "Disk|127.0.0.1|Local Database"
        let output = """
        DATABASE \(hex(db))
        ITEM \(hex("UPDLV")) -
        ITEM \(hex("Clip Test é")) \(hex("2026")),\(hex("Clients, Inc"))
        CURRENT \(hex("UPDLV"))
        LISTED
        """
        guard case .listed(let listing) = ResolveProjectList.parse(output) else { return XCTFail() }
        XCTAssertEqual(listing.projects, [
            .init(name: "UPDLV", database: db, folder: []),
            .init(name: "Clip Test é", database: db, folder: ["2026", "Clients, Inc"]),
        ])
        XCTAssertEqual(listing.current, "UPDLV")
        XCTAssertEqual(listing.projects[1].path, "2026 / Clients, Inc / Clip Test é")
    }

    func testFailures() {
        XCTAssertEqual(ResolveProjectList.parse("NO_RESOLVE\n"), .unavailable)
        XCTAssertEqual(ResolveProjectList.parse("DATABASE 41\nERROR Could not open Resolve project root\n"),
                       .failed("Could not open Resolve project root"))
        if case .failed = ResolveProjectList.parse("DATABASE 41\nITEM 41 -\n") {} else {
            XCTFail("An interrupted listing must not be used")
        }
    }

    func testSuggestsProjectMatchingShoot() {
        let p = ["Other", "UPDLV", "updlv - bts"].map { ResolveProjectList.Project(name: $0, database: "d", folder: []) }
        XCTAssertEqual(ResolveProjectList.suggested(in: p, shootNames: ["UPDLV - BTS"], current: "Other")?.name, "updlv - bts")
        XCTAssertEqual(ResolveProjectList.suggested(in: Array(p.prefix(2)), shootNames: ["UPDLV - BTS"], current: "Other")?.name, "UPDLV")
        XCTAssertEqual(ResolveProjectList.suggested(in: p, shootNames: ["Day1"], current: "UPDLV")?.name, "UPDLV")
        XCTAssertEqual(ResolveProjectList.suggested(in: p, shootNames: ["Day1"], current: nil)?.name, "Other")
    }

    func testScriptIsBundled() {
        XCTAssertTrue(ResolveProjectList.script.contains("GetProjectListInCurrentFolder"))
    }
}
