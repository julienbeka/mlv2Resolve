// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// Chooses which A1 logs (and which lag range) to search for a clip.
public enum LogMatcher {
    /// Half-width of the search window around the expected position, in seconds.
    public static let windowSeconds = 30.0

    /// Half-width of the search window around the position given by the clips shot around the same time.
    public static let localWindowSeconds = 3.0
    /// Away from that position, only a match at least this strong is believed (a camera clock that was changed).
    public static let minR2AwayFromNeighbours = 0.8

    /// Skew convention: camera time = A1 time − skew (A1 = camera + skew).
    /// With a known skew only logs overlapping the expected clip interval ±30 s
    /// are returned, closest first, each searched at expected ± 30 s. Without,
    /// every log is returned (closest start first) with the full range.
    public static func candidates(for clip: ClipTiming, logs: [A1Log], skew: TimeInterval?, window: TimeInterval = windowSeconds)
        -> [(log: A1Log, searchMs: ClosedRange<Int>)] {
        let clipMs = Int((clip.duration * 1000).rounded())
        guard let skew else {
            return logs
                .sorted { abs($0.start.timeIntervalSince(clip.start)) < abs($1.start.timeIntervalSince(clip.start)) }
                .map { ($0, (-clipMs)...Int(($0.duration * 1000).rounded())) }
        }
        let w = window
        var out: [(log: A1Log, searchMs: ClosedRange<Int>, key: Double)] = []
        for log in logs {
            let expected = clip.start.timeIntervalSince(log.start) + skew  // clip start in log time (s)
            let lo = expected - w, hi = expected + clip.duration + w
            guard hi >= 0, lo <= log.duration else { continue }
            let ms = Int((expected * 1000).rounded())
            let wms = Int(w * 1000)
            let dist = expected < 0 ? -expected : max(0, expected - log.duration)
            let key = dist * 1e6 + abs(expected - log.duration / 2)  // inside-log ties: nearest the log centre
            out.append((log, (ms - wms)...(ms + wms), key))
        }
        return out.sorted { $0.key < $1.key }.map { ($0.log, $0.searchMs) }
    }

    /// Clock-only placement: the log covering the whole expected clip span (clip start + skew), and the lag in ms.
    /// nil when no single log covers it, since a partial excerpt would stabilize part of the clip with no data.
    public static func approximatePlacement(for clip: ClipTiming, logs: [A1Log], skew: TimeInterval) -> (log: A1Log, lagMs: Int)? {
        logs.lazy.compactMap { log -> (log: A1Log, lagMs: Int)? in
            let expected = clip.start.timeIntervalSince(log.start) + skew
            guard expected >= 0, expected + clip.duration <= log.duration else { return nil }
            return (log, Int((expected * 1000).rounded()))
        }.first
    }

    /// Clock offset around `date`: median of the 5 synced clips shot nearest to it, since the clocks drift by seconds
    /// over a shoot. nil below 3 clips, too few to outvote a wrong sync.
    public static func localSkew(at date: Date, _ synced: [(clip: ClipTiming, log: A1Log, lagMs: Int)]) -> TimeInterval? {
        guard synced.count >= 3 else { return nil }
        return estimateSkew(Array(synced.sorted {
            abs($0.clip.start.timeIntervalSince(date)) < abs($1.clip.start.timeIntervalSince(date))
        }.prefix(5)))
    }

    /// Median over synced entries of (log.start + lagMs/1000 − clip.start); nil if empty.
    public static func estimateSkew(_ synced: [(clip: ClipTiming, log: A1Log, lagMs: Int)]) -> TimeInterval? {
        let v = synced.map { $0.log.start.timeIntervalSince($0.clip.start) + Double($0.lagMs) / 1000 }.sorted()
        guard !v.isEmpty else { return nil }
        let n = v.count
        return n % 2 == 1 ? v[n / 2] : (v[n / 2 - 1] + v[n / 2]) / 2
    }
}
