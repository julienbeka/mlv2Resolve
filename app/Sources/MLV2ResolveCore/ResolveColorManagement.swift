// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// Applied only when preparing a new Resolve project and its timeline.
public enum ResolveColorManagement: String, CaseIterable, Sendable {
    case conversionRec709A
    case kodak2383
    /// KOLOR's free Kubik KINO LUT, a 2383-inspired look built from DaVinci Intermediate / DWG.
    case kubikKino

    /// Download page of the Kubik LUTs, which also describes the KINO look.
    public static let kubikURL = URL(string: "https://kolor.company/kubik-luts-for-final-cut-pro-and-davinci-resolve/")!

    public var timelineTemplateURL: URL {
        Bundle.module.url(forResource: "resolve-timeline-empty", withExtension: "drt")!
    }
    /// Contains a temporary member clip so Resolve initializes both color-group graphs on import.
    /// Kubik reuses the two-node Kodak model: its Cineon CST is disabled, the LUT reads DWG directly.
    public var colorTemplateURL: URL {
        let name = self == .conversionRec709A ? "resolve-color-rec709-a" : "resolve-color-kodak2383"
        return Bundle.module.url(forResource: name, withExtension: "drt")!
    }
    public var nodeCount: Int { self == .conversionRec709A ? 1 : 2 }
    /// Post-clip nodes left disabled after import.
    public var disabledPostNodes: [Int] { self == .kubikKino ? [1] : [] }
    /// Post-clip node receiving `lutPath`.
    public var lutNode: Int { 2 }
    /// Path relative to Resolve's LUT folder, as `SetLUT` expects.
    public var lutPath: String? {
        switch self {
        case .conversionRec709A: return nil
        case .kodak2383: return "Film Looks/Rec709 Kodak 2383 D60.cube"
        case .kubikKino: return "Kubik/KUBIK KINO_DaVinci Intermediate - DWG_to_Rec709_33x.cube"
        }
    }
    /// Third-party LUTs must be installed by the user; Resolve's own LUTs are always present.
    public var requiresInstalledLUT: Bool { self == .kubikKino }

    public static var lutRoots: [URL] {
        let suffix = "Application Support/Blackmagic Design/DaVinci Resolve/LUT"
        return [URL(fileURLWithPath: "/Library").appendingPathComponent(suffix),
                FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library").appendingPathComponent(suffix)]
    }

    public func isLUTInstalled(roots: [URL] = ResolveColorManagement.lutRoots,
                               fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }) -> Bool {
        guard requiresInstalledLUT, let lutPath else { return true }
        return roots.contains { fileExists($0.appendingPathComponent(lutPath).path) }
    }
}
