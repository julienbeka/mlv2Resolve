// SPDX-License-Identifier: GPL-3.0-or-later
import XCTest
@testable import MLV2ResolveCore

final class ClipPreviewStoreTests: XCTestCase {
    private var tmp: URL!
    private let fm = FileManager.default

    override func setUpWithError() throws {
        tmp = fm.temporaryDirectory.appendingPathComponent("previews-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
    }
    override func tearDown() { try? fm.removeItem(at: tmp) }

    private func mlv(_ frames: UInt32, in folder: String = "a", date: Double = 1_793_211_705) throws -> URL {
        let dir = tmp.appendingPathComponent(folder, isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        var d = Data("MLVI".utf8) + Data(count: 48)
        withUnsafeBytes(of: frames.littleEndian) { d.replaceSubrange(36..<40, with: $0) }
        let url = dir.appendingPathComponent("A001.MLV")
        try d.write(to: url)
        try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: date)], ofItemAtPath: url.path)
        return url
    }

    func testThumbnailSurvivesAMoveButNotAChange() throws {
        let store = ClipPreviewStore(directory: tmp.appendingPathComponent("cache"))
        let key = try XCTUnwrap(ClipPreviewStore.key(files: [try mlv(9)], squeeze: 1))
        XCTAssertNil(store.read(key))
        store.write(Data([1, 2]), key)
        let moved = ClipPreviewStore.key(files: [try mlv(9, in: "other disk", date: 1_793_211_705 - 0.4)], squeeze: 1)
        XCTAssertEqual(moved.flatMap(store.read), Data([1, 2]))
        XCTAssertNotEqual(ClipPreviewStore.key(files: [try mlv(9)], squeeze: 3), key)
        XCTAssertNotEqual(ClipPreviewStore.key(files: [try mlv(9, in: "b", date: 1_793_300_000)], squeeze: 1), key)
        XCTAssertNil(ClipPreviewStore.key(files: [tmp.appendingPathComponent("absent.MLV")], squeeze: 1))
    }

    func testPruneKeepsTheNewest() throws {
        let store = ClipPreviewStore(directory: tmp.appendingPathComponent("cache"), maxBytes: 25)
        for (i, key) in ["old", "mid", "new"].enumerated() {
            store.write(Data(count: 10), key)
            try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: Double(1000 * i))],
                                 ofItemAtPath: store.directory.appendingPathComponent(key + ".jpg").path)
        }
        store.prune()
        XCTAssertNil(store.read("old")); XCTAssertNotNil(store.read("mid")); XCTAssertNotNil(store.read("new"))
    }

    func testMiddleFrameFromHeaderThenFallbacks() throws {
        let dir = tmp.appendingPathComponent("A001MLV_1_x", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        func frame(_ i: Int) -> URL { dir.appendingPathComponent(String(format: "A001MLV_1_x_%06d.dng", i)) }
        for i in 1..<9 { fm.createFile(atPath: frame(i).path, contents: nil) }
        XCTAssertEqual(ClipPreviewStore.frame(in: dir, mlv: try mlv(9))?.lastPathComponent, frame(4).lastPathComponent)
        // Wrong or missing count, and no frame 0: the folder is listed.
        XCTAssertEqual(ClipPreviewStore.frame(in: dir, mlv: try mlv(900))?.lastPathComponent, frame(4).lastPathComponent)
        fm.createFile(atPath: frame(0).path, contents: nil)
        XCTAssertEqual(ClipPreviewStore.frame(in: dir, mlv: try mlv(0))?.lastPathComponent, frame(0).lastPathComponent)
    }
}
