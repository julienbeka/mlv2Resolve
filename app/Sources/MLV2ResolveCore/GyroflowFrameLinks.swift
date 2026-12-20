// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// A folder of symbolic links to a clip's DNG frames, outside the MLVFS mount.
///
/// Gyroflow's player (MDK/FFmpeg image2) finds only the first frame of a numbered
/// `%06d.dng` sequence read directly on the fuse-t mount (1 frame at 25 fps: no seeking),
/// but the whole sequence through links to the same files. The `.gyroflow` project's
/// `videofile` therefore points here: `<shoot>/.mlv2resolve-gyro/frames/<clip>/`.
public enum GyroflowFrameLinks {
    public static func directory(destination: URL, clipDir: URL) -> URL {
        destination.deletingLastPathComponent()
            .appendingPathComponent(".mlv2resolve-gyro", isDirectory: true)
            .appendingPathComponent("frames", isDirectory: true)
            .appendingPathComponent(clipDir.lastPathComponent, isDirectory: true)
    }

    static func frameName(clipDir: URL, index: Int) -> String {
        String(format: "%@_%06d.dng", clipDir.lastPathComponent, index)
    }

    /// (Re)creates links `<clip>_000000.dng`…`<clip>_<frames-1>.dng` to the frames in `clipDir`.
    /// Links stay valid whenever the shoot is mounted again at the same place.
    public static func create(destination: URL, clipDir: URL, frames: Int) throws {
        let fm = FileManager.default
        let dir = directory(destination: destination, clipDir: clipDir)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        var wanted = Set<String>()
        for i in 0..<max(frames, 0) {
            let name = frameName(clipDir: clipDir, index: i)
            wanted.insert(name)
            let link = dir.appendingPathComponent(name).path
            let target = clipDir.appendingPathComponent(name).path
            if (try? fm.destinationOfSymbolicLink(atPath: link)) == target { continue }
            if (try? fm.attributesOfItem(atPath: link)) != nil { try fm.removeItem(atPath: link) }
            try fm.createSymbolicLink(atPath: link, withDestinationPath: target)
        }
        for name in (try? fm.contentsOfDirectory(atPath: dir.path)) ?? [] where !wanted.contains(name) {
            try? fm.removeItem(at: dir.appendingPathComponent(name))
        }
    }
}
