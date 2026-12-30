// SPDX-License-Identifier: GPL-3.0-or-later
import CryptoKit
import Foundation

/// Developed clip thumbnails kept on disk. A clip is recognized by its files' names, sizes and dates, not by its
/// folder, so thumbnails survive a relaunch and a move to another disk.
public struct ClipPreviewStore: Sendable {
    public let directory: URL
    private let maxBytes: Int

    public init(directory: URL, maxBytes: Int = 200 * 1024 * 1024) {
        self.directory = directory; self.maxBytes = maxBytes
    }

    /// nil when a file cannot be read. `squeeze` is part of it: the DNG is developed with the corrected sampling.
    public static func key(files: [URL], squeeze: Int) -> String? {
        guard !files.isEmpty else { return nil }
        var parts = ["1", String(squeeze)]
        for file in files {
            guard let a = try? FileManager.default.attributesOfItem(atPath: file.path),
                  let size = a[.size] as? Int, let date = a[.modificationDate] as? Date else { return nil }
            // Whole seconds, in steps of 2: exFAT and FAT disks round dates.
            parts += [file.lastPathComponent, String(size), String(Int(date.timeIntervalSince1970) / 2)]
        }
        return SHA256.hash(data: Data(parts.joined(separator: "/").utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    private func url(_ key: String) -> URL { directory.appendingPathComponent(key + ".jpg") }

    public func read(_ key: String) -> Data? { try? Data(contentsOf: url(key)) }

    public func write(_ data: Data, _ key: String) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? data.write(to: url(key), options: .atomic)
    }

    /// Deletes the oldest thumbnails beyond the size limit.
    public func prune() {
        let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey]
        let files = ((try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys))) ?? [])
            .filter { $0.pathExtension == "jpg" }
            .compactMap { u in (try? u.resourceValues(forKeys: keys)).map { (u, $0.fileSize ?? 0, $0.contentModificationDate ?? .distantPast) } }
            .sorted { $0.2 > $1.2 }
        var total = 0
        for (file, size, _) in files {
            total += size
            if total > maxBytes { try? FileManager.default.removeItem(at: file) }
        }
    }

    /// The middle frame of the clip folder `directory`, from the frame count of the MLV header. Listing the folder
    /// is what made thumbnails slow (up to 0.5 s each on the mount), so it is only the last resort.
    public static func frame(in directory: URL, mlv: URL) -> URL? {
        let count = MLVHeader.frameCount(of: mlv) ?? 0
        for index in [count / 2, 0] {
            let url = directory.appendingPathComponent(directory.lastPathComponent + String(format: "_%06d.dng", index))
            if FileManager.default.fileExists(atPath: url.path) { return url }
        }
        return ResolveProject.sequence(in: directory).map {
            URL(fileURLWithPath: $0.pattern.replacingOccurrences(of: "%06d", with: String(format: "%06d", $0.first + ($0.last - $0.first) / 2)))
        }
    }
}
