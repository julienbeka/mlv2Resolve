// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI
import ImageIO
import CoreImage
import UniformTypeIdentifiers
import MLV2ResolveCore

/// Serial decoding bounds simultaneous FUSE reads. Cached bytes are capped at 16 MB.
private actor PreviewLoader {
    static let shared = PreviewLoader()
    private let cache = NSCache<NSURL, NSData>()
    init() { cache.totalCostLimit = 16 * 1024 * 1024; cache.countLimit = 48 }
    func load(directory: URL) -> Data? {
        if let cached = cache.object(forKey: directory as NSURL) { return cached as Data }
        let sequence = ResolveProject.sequence(in: directory)
        var candidates: [URL] = []
        if let sequence {
            let frame = sequence.first + (sequence.last - sequence.first) / 2
            candidates.append(URL(fileURLWithPath: sequence.pattern.replacingOccurrences(of: "%06d", with: String(format: "%06d", frame))))
        }
        candidates.append(directory.appendingPathComponent("_PREVIEW.gif"))
        for url in candidates {
            guard let cg = url.pathExtension.lowercased() == "dng" ? rawThumbnail(url) : thumbnail(url) else { continue }
            let output = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil) else { continue }
            CGImageDestinationAddImage(destination, cg, nil)
            guard CGImageDestinationFinalize(destination) else { continue }
            let data = output as Data
            cache.setObject(data as NSData, forKey: directory as NSURL, cost: data.count)
            return data
        }
        return nil
    }
    func discard(_ directory: URL) { cache.removeObject(forKey: directory as NSURL) }

    private static let maxPixelSize: CGFloat = 960
    private let context = CIContext(options: [.cacheIntermediates: false])

    /// Develops the DNG at reduced size. ImageIO's thumbnail path garbles DNGs with a non-square DefaultScale
    /// (1x3 anamorphic: 1600×2008 shown as 4800×2008), while Core Image's RAW filter applies it.
    private func rawThumbnail(_ url: URL) -> CGImage? {
        guard let filter = CIRAWFilter(imageURL: url) else { return nil }
        let native = filter.nativeSize
        guard native.width > 0, native.height > 0 else { return nil }
        filter.scaleFactor = Float(min(1, Self.maxPixelSize / max(native.width, native.height)))
        guard let image = filter.outputImage, !image.extent.isInfinite, !image.extent.isEmpty else { return nil }
        return context.createCGImage(image, from: image.extent)
    }

    private func thumbnail(_ url: URL) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: Self.maxPixelSize, kCGImageSourceCreateThumbnailWithTransform: true] as CFDictionary)
    }
}

struct ClipPreview: View {
    let clip: Clip
    let shoot: Shoot
    @ObservedObject var state: AppState
    @State private var image: NSImage?
    @State private var squeeze = 1
    @State private var loading = true
    @State private var expanded = false
    @State private var directory: URL?

    var body: some View {
        Button { if image != nil { expanded = true } } label: {
            ZStack {
                RoundedRectangle(cornerRadius: 9).fill(.black.opacity(0.8))
                if let image { Image(nsImage: image).resizable().aspectRatio(image.size.width * Double(squeeze) / image.size.height, contentMode: .fit) }
                else if loading { ProgressView().controlSize(.small) }
                else { Image(systemName: "photo").foregroundStyle(.secondary) }
            }.frame(width: 96, height: 62).clipShape(RoundedRectangle(cornerRadius: 9))
        }
        .buttonStyle(.plain)
        .help(image == nil ? "Preview unavailable" : "Enlarge Preview")
        .accessibilityLabel(Text("Preview of \(clip.name)"))
        .task(id: state.mounted.contains(GyroSyncCoordinator.key(of: shoot))) {
            guard state.mounted.contains(GyroSyncCoordinator.key(of: shoot)) else {
                image = nil; loading = false
                if let directory { await PreviewLoader.shared.discard(directory) }
                return
            }
            loading = true
            guard let dir = await state.previewDirectory(clip: clip, shoot: shoot) else { loading = false; return }
            directory = dir
            squeeze = await state.previewSqueeze(clip: clip, shoot: shoot)
            let data = await PreviewLoader.shared.load(directory: dir)
            guard !Task.isCancelled else { return }
            image = data.flatMap(NSImage.init(data:)); loading = false
        }
        .onDisappear {
            image = nil
            if let directory { Task { await PreviewLoader.shared.discard(directory) } }
        }
        .sheet(isPresented: $expanded) {
            VStack(spacing: 16) {
                HStack {
                    Text(verbatim: clip.name).font(.headline)
                    Spacer()
                    Button("Close") { expanded = false }.keyboardShortcut(.cancelAction)
                }
                if let image { Image(nsImage: image).resizable().aspectRatio(image.size.width * Double(squeeze) / image.size.height, contentMode: .fit).frame(maxWidth: .infinity, maxHeight: .infinity) }
            }.padding(24).frame(width: 760, height: 500)
        }
    }
}
