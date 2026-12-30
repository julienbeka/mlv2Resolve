// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI
import AppKit
import MLV2ResolveCore

/// File size in the app's language (decimal units, like Finder). `ByteCountFormatter` cannot be pointed at the app's
/// preferred localization (it prints "GB" even in French), so the units are chosen from the UI language.
func localizedSize(_ bytes: Int64, language: String = Bundle.main.preferredLocalizations.first ?? "en") -> String {
    let french = language.hasPrefix("fr")
    let units: [(String, Double)] = french
        ? [("To", 1e12), ("Go", 1e9), ("Mo", 1e6), ("Ko", 1e3)]
        : [("TB", 1e12), ("GB", 1e9), ("MB", 1e6), ("KB", 1e3)]
    let b = Double(bytes)
    for (u, v) in units where b >= v {
        let n = NumberFormatter()
        n.locale = Locale(identifier: french ? "fr_FR" : "en_US")
        n.maximumFractionDigits = b / v < 10 ? 1 : 0
        return "\(n.string(from: NSNumber(value: b / v)) ?? "") \(u)"
    }
    return french ? "\(bytes) octets" : "\(bytes) bytes"
}

func shootTitle(_ s: Shoot) -> String {
    let n = s.clips.count
    return String(localized: "\(s.name) — \(String(localized: "\(n) clips")) · \(localizedSize(s.totalBytes))")
}

/// Actions shared by the menu and the main window.
@MainActor
enum MenuActions {
    static var resolveURL: URL? { resolveAppURL(fileExists: { FileManager.default.fileExists(atPath: $0) }) }

    static func openResolve(state: AppState) {
        guard let url = resolveURL else { return }
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
    }

    static func confirmSwitch(_ current: String, _ target: String) async -> Bool {
        let alert = NSAlert()
        alert.messageText = String(localized: "Switch Resolve project?")
        alert.informativeText = String(localized: "Save “\(current)” and open “\(target)”? Resolve will save the current project before switching.")
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.addButton(withTitle: String(localized: "Save and Open"))
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertSecondButtonReturn
    }

    static func openLinked(_ link: ResolveProjectStore.Link, state: AppState) {
        guard let url = resolveURL else { return }
        Task {
            let result = await state.openLinkedProject(link, launch: {
                _ = try await NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
            }, confirmSwitch: confirmSwitch, confirmAddClips: { count, project in
                let alert = NSAlert()
                alert.messageText = String(localized: "New clips detected")
                alert.informativeText = String(localized: "Add \(count) new clips to “\(project)” and apply the same processing, including desqueeze?")
                alert.addButton(withTitle: String(localized: "Open Without Adding"))
                alert.addButton(withTitle: String(localized: "Add Clips"))
                let timeline = NSButton(checkboxWithTitle: String(localized: "Also add to the All shots timeline"), target: nil, action: nil)
                timeline.state = .off
                alert.accessoryView = timeline
                NSApp.activate(ignoringOtherApps: true)
                guard alert.runModal() == .alertSecondButtonReturn else { return .skip }
                return timeline.state == .on ? .allShots : .mediaOnly
            })
            if let result { showDetail(result.text, style: result.isError ? .warning : .informational) {} }
        }
    }

    /// Lists the projects of Resolve's library, links the chosen one to the mounted shoots, then opens it.
    static func linkExisting(state: AppState) {
        guard let url = resolveURL, !state.mounted.isEmpty else { return }
        Task {
            guard let outcome = await state.listResolveProjects(launch: {
                _ = try await NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
            }) else { return }
            let listing: ResolveProjectList.Listing
            switch outcome {
            case .listed(let l): listing = l
            case .unavailable:
                let message = ResolveProject.message(.unavailable)
                showDetail(message.text, style: .warning) {}
                return
            case .failed(let text):
                showDetail(text, style: .warning) {}
                return
            }
            guard !listing.projects.isEmpty else {
                showDetail(String(localized: "This Resolve project library has no project yet. Use Create Project instead."), style: .informational) {}
                return
            }
            let popup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 360, height: 26), pullsDown: false)
            popup.addItems(withTitles: listing.projects.map(\.path))
            let suggested = ResolveProjectList.suggested(in: listing.projects, shootNames: state.mountedShootNames,
                                                         current: listing.current)
            if let suggested, let index = listing.projects.firstIndex(of: suggested) { popup.selectItem(at: index) }
            let alert = NSAlert()
            alert.messageText = String(localized: "Link Existing Project")
            let shoots = state.mountedShootNames.joined(separator: ", ")
            alert.informativeText = String(localized: "Choose the Resolve project to use for \(shoots). The project is opened next; clips missing from it can then be added.")
            popup.setAccessibilityLabel(alert.messageText)
            alert.accessoryView = popup
            alert.addButton(withTitle: String(localized: "Link and Open"))
            alert.addButton(withTitle: String(localized: "Cancel"))
            NSApp.activate(ignoringOtherApps: true)
            guard alert.runModal() == .alertFirstButtonReturn,
                  listing.projects.indices.contains(popup.indexOfSelectedItem),
                  let link = state.linkResolveProject(listing.projects[popup.indexOfSelectedItem]) else { return }
            openLinked(link, state: state)
        }
    }

    static func createProject(state: AppState) {
        guard resolveURL != nil, !state.openingResolve, !state.waitingForResolveGyro else { return }
        Task {
            // Header reads are short, but stay off the main thread for shoots with many clips.
            let rates = await state.mountedFrameRates()
            createProject(state: state, detectedFrameRates: rates)
        }
    }

    private static func createProject(state: AppState, detectedFrameRates: [Double]) {
        guard let url = resolveURL, !state.openingResolve, !state.waitingForResolveGyro else { return }
        let titlePrompt = NSAlert()
        titlePrompt.messageText = String(localized: "Create Project")
        titlePrompt.informativeText = String(localized: "Title of the project to create")
        let titleField = NSTextField(string: state.resolvedProjectName)
        titleField.frame = NSRect(x: 0, y: 0, width: 320, height: 24)
        titleField.setAccessibilityLabel(titlePrompt.informativeText)
        let frameRates = FrameRateControls(state: state, detected: detectedFrameRates)
        let accessory = NSStackView(views: [titleField] + frameRates.views)
        accessory.orientation = .vertical
        accessory.alignment = .leading
        accessory.spacing = 8
        accessory.frame = NSRect(x: 0, y: 0, width: 320, height: accessory.fittingSize.height)
        titleField.widthAnchor.constraint(equalToConstant: 320).isActive = true
        titlePrompt.accessoryView = accessory
        let createButton = titlePrompt.addButton(withTitle: String(localized: "Create Project"))
        titlePrompt.addButton(withTitle: String(localized: "Cancel"))
        let titleDelegate = ProjectTitleFieldDelegate(createButton: createButton)
        titleField.delegate = titleDelegate
        titlePrompt.window.initialFirstResponder = titleField
        NSApp.activate(ignoringOtherApps: true)
        let titleResponse = withExtendedLifetime(titleDelegate) { titlePrompt.runModal() }
        guard titleResponse == .alertFirstButtonReturn else { return }
        let title = titleField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return }
        state.projectName = title
        let frameRate = frameRates.selectedFrameRate
        if let slowMotion = frameRates.slowMotion { state.slowMotionHighFrameRates = slowMotion }
        var waitForGyro = false
        if state.gyro?.progress.isActive == true {
            let alert = NSAlert()
            alert.messageText = String(localized: "Gyro files are still being prepared")
            alert.informativeText = String(localized: "Some .gyroflow files are not ready yet. Wait for gyro sync to finish before editing these clips.")
            alert.addButton(withTitle: String(localized: "Wait"))
            alert.addButton(withTitle: String(localized: "Open Anyway"))
            alert.addButton(withTitle: String(localized: "Cancel"))
            NSApp.activate(ignoringOtherApps: true)
            let response = alert.runModal()
            guard response != .alertThirdButtonReturn else { return }
            waitForGyro = response == .alertFirstButtonReturn
        }
        Task {
            if waitForGyro, !(await state.waitForResolveGyro()) { return }
            let result = await state.openResolveProjects(launch: {
                _ = try await NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
            }, confirmSwitch: { current, target in
                let alert = NSAlert()
                alert.messageText = String(localized: "Switch Resolve project?")
                alert.informativeText = String(localized: "Save “\(current)” and open “\(target)”? Resolve will save the current project before switching.")
                alert.addButton(withTitle: String(localized: "Cancel"))
                alert.addButton(withTitle: String(localized: "Save and Open"))
                NSApp.activate(ignoringOtherApps: true)
                return alert.runModal() == .alertSecondButtonReturn
            }, createOnly: true, frameRate: frameRate)
            if let result { showDetail(result.text, style: result.isError ? .warning : .informational) {} }
        }
    }

    static func desqueeze(state: AppState) {
        Task {
            guard let result = await state.desqueezeInResolve() else { return }
            showDetail(result.text, style: result.isError ? .warning : .informational) {}
        }
    }

    static func showDNGsInFinder() {
        let root = MountPaths.defaultRoot
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        NSWorkspace.shared.open(root)
    }

    static func addFolders(state: AppState) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = String(localized: "Add")
        NSApp.activate(ignoringOtherApps: true)
        if panel.runModal() == .OK, !panel.urls.isEmpty {
            let urls = panel.urls
            Task { await state.add(folders: urls) }
        }
    }

    static func showDetail(_ text: String, style: NSAlert.Style, clear: () -> Void) {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.alertStyle = style
        a.messageText = "mlv2Resolve"
        a.informativeText = text
        a.addButton(withTitle: String(localized: "OK"))
        a.runModal()
        clear()
    }
}

/// Timeline cadence controls of the creation modal: the most frequent cadence is preselected,
/// and 23.976/24/25 fps are always offered so 36/48 fps clips can become slow motion.
@MainActor
private struct FrameRateControls {
    let popup: NSPopUpButton
    let slowMotionBox: NSButton?
    let views: [NSView]
    private let rates: [Double]

    init(state: AppState, detected: [Double]) {
        let choice = ResolveProject.frameRateChoice(detected: detected)
        let preferred = state.timelineFrameRate ?? choice.suggested
        rates = Set(choice.options + [preferred]).sorted()
        let label = NSTextField(labelWithString: String(localized: "Timeline Frame Rate"))
        label.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        label.textColor = .secondaryLabelColor
        popup = NSPopUpButton(frame: .zero, pullsDown: false)
        let counts = Dictionary(grouping: detected.map { ($0 * 1000).rounded() / 1000 }, by: { $0 }).mapValues(\.count)
        for rate in rates {
            var title = formatNumber(rate, digits: rate == rate.rounded() ? 0 : 3) + " fps"
            if let count = counts[rate] { title += " · " + String(localized: "\(count) clips") }
            popup.addItem(withTitle: title)
        }
        popup.selectItem(at: rates.firstIndex(of: preferred) ?? 0)
        popup.setAccessibilityLabel(label.stringValue)
        var views: [NSView] = [label, popup]
        if !choice.highSpeedRates.isEmpty {
            let speeds = choice.highSpeedRates.map { formatNumber($0, digits: $0 == $0.rounded() ? 0 : 3) }.joined(separator: ", ")
            let box = NSButton(checkboxWithTitle: String(localized: "Play \(speeds) fps clips in slow motion"), target: nil, action: nil)
            box.state = state.slowMotionHighFrameRates ? .on : .off
            let hint = NSTextField(wrappingLabelWithString: String(localized: "High frame rate clips are conformed to the timeline frame rate: every frame is kept, so 48 fps plays at 50 % on a 24 fps timeline."))
            hint.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            hint.textColor = .secondaryLabelColor
            hint.preferredMaxLayoutWidth = 320
            slowMotionBox = box
            views += [box, hint]
        } else {
            slowMotionBox = nil
        }
        self.views = views
    }

    var selectedFrameRate: Double { rates[max(0, popup.indexOfSelectedItem)] }
    /// nil when no high frame rate clip was detected: the saved preference is left unchanged.
    var slowMotion: Bool? { slowMotionBox.map { $0.state == .on } }
}

/// Keep Return and the creation button disabled until the modal has a title.
@MainActor
private final class ProjectTitleFieldDelegate: NSObject, NSTextFieldDelegate {
    private let createButton: NSButton

    init(createButton: NSButton) { self.createButton = createButton }

    func controlTextDidChange(_ notification: Notification) {
        guard let field = notification.object as? NSTextField else { return }
        createButton.isEnabled = !field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

struct MenuLabel: View {
    @ObservedObject var state: AppState
    var body: some View {
        HStack(spacing: 2) {
            if state.alert != nil || state.needsFuseT {
                Image(systemName: "exclamationmark.triangle")
            } else {
                Image("MenuIcon")
                    .renderingMode(.template)
                    .resizable().scaledToFit()
                    .frame(width: 24, height: 18)
                    .accessibilityLabel("mlv2Resolve")
                if !state.mounted.isEmpty { Text("\(state.mounted.count)") }
            }
            if let gyro = state.gyro { GyroMenuActivity(gyro: gyro) }
        }
    }
}

struct MenuContent: View {
    @ObservedObject var state: AppState

    private func shootItems(_ shoots: [Shoot]) -> some View {
        ForEach(shoots, id: \.folder) { shoot in
            let on = state.mounted.contains(shoot.folder.standardizedFileURL.path)
            Button {
                Task { await state.toggle(shoot) }
            } label: {
                if on { Label(shootTitle(shoot), systemImage: "circle.fill").foregroundStyle(.green) }
                else { Text(shootTitle(shoot)) }
            }
            .disabled(state.busy.contains(shoot.folder.standardizedFileURL.path))
        }
    }

    var body: some View {
        if state.needsFuseT {
            Button("Install FUSE-T…") { AppDelegate.shared?.showOnboarding() }
            Divider()
        }
        if let alert = state.alert {
            Button("⚠︎ Problem — See Details") { MenuActions.showDetail(alert, style: .warning) { state.clearAlert() } }
            Divider()
        }
        if let info = state.info {
            Button("ℹ︎ Resolve Tip") { MenuActions.showDetail(info, style: .informational) { state.clearInfo() } }
            Divider()
        }
        if state.folders.isEmpty { Text("No folder added") }
        ForEach(state.folders, id: \.self) { folder in
            Text(verbatim: folder.lastPathComponent)
            shootItems(state.shoots(in: folder))
        }
        if let gyro = state.gyro { GyroProgressLabel(gyro: gyro) }
        Divider()
        Button("Add Folder…") { MenuActions.addFolders(state: state) }
        Button("Mount All") { Task { await state.mountAll() } }
            .disabled(!state.busy.isEmpty || state.shoots.allSatisfy { state.mounted.contains(GyroSyncCoordinator.key(of: $0)) })
        Button("Create Project") { MenuActions.createProject(state: state) }
            .disabled(state.mounted.isEmpty || state.openingResolve || state.waitingForResolveGyro)
        Button("Link Existing Project…") { MenuActions.linkExisting(state: state) }
            .disabled(state.mounted.isEmpty || MenuActions.resolveURL == nil || state.openingResolve || state.waitingForResolveGyro || state.desqueezing)
        Button("Open Resolve") { MenuActions.openResolve(state: state) }
            .disabled(MenuActions.resolveURL == nil || state.openingResolve || state.waitingForResolveGyro || state.desqueezing)
        Button("Desqueeze in Resolve") { MenuActions.desqueeze(state: state) }
            .disabled(state.desqueezing || state.openingResolve || state.waitingForResolveGyro || state.desqueezeTargets.isEmpty || MenuActions.resolveURL == nil)
        Button("Show DNGs in Finder") { MenuActions.showDNGsInFinder() }
        Divider()
        Button("Unmount All") {
            Task { await state.unmountAll() }
        }
        .disabled(state.mounted.isEmpty)
        Button("Open mlv2Resolve Window") { AppDelegate.shared?.showMainWindow() }
        Button("Settings…") {
            AppDelegate.shared?.showSettings(state: state)
        }
        Button("Quit mlv2Resolve") { NSApp.terminate(nil) }
    }
}
