// SPDX-License-Identifier: GPL-3.0-or-later
import XCTest
@testable import MLV2ResolveCore

final class GyroflowFrameLinksTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    func testCreatesOneLinkPerFrameAndPrunesStaleOnes() throws {
        let clipDir = root.appendingPathComponent("mount/clip_1", isDirectory: true)
        let dest = root.appendingPathComponent("shoot/clip_000000.gyroflow")
        let dir = GyroflowFrameLinks.directory(destination: dest, clipDir: clipDir)
        XCTAssertEqual(dir.path, root.appendingPathComponent("shoot/.mlv2resolve-gyro/frames/clip_1").path)

        try GyroflowFrameLinks.create(destination: dest, clipDir: clipDir, frames: 5)
        let fm = FileManager.default
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: dir.path).sorted(),
                       (0..<5).map { String(format: "clip_1_%06d.dng", $0) })
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: dir.appendingPathComponent("clip_1_000004.dng").path),
                       clipDir.appendingPathComponent("clip_1_000004.dng").path)

        // Fewer frames (re-export) and an unrelated stale file: extra links are removed, idempotent otherwise.
        try fm.createSymbolicLink(atPath: dir.appendingPathComponent("stale.dng").path, withDestinationPath: "/nowhere")
        try GyroflowFrameLinks.create(destination: dest, clipDir: clipDir, frames: 3)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: dir.path).sorted(),
                       (0..<3).map { String(format: "clip_1_%06d.dng", $0) })
    }

    func testProjectVideofileUsesLinkFolder() throws {
        let clipDir = URL(fileURLWithPath: "/x/mount dir/clip_1")
        let video = URL(fileURLWithPath: "/x/shoot/.mlv2resolve-gyro/frames/clip_1")
        let t = ClipTiming(start: Date(), frames: 10, fps: 48, width: 1736, height: 736, squeeze: 1)
        let data = try GyroflowProject.make(clipDir: clipDir, timing: t, log: URL(fileURLWithPath: "/x/log.bin"),
                                            offsetMs: 0, calibration: [:], position: .top, videoDir: video)
        let p = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(p["videofile"] as? String,
                       "file:////x/shoot/.mlv2resolve-gyro/frames/clip_1/clip_1_%2506d.dng")
    }
}
