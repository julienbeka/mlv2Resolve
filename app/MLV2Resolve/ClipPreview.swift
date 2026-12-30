// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI
import ImageIO
import CoreImage
import UniformTypeIdentifiers
import MLV2ResolveCore

/// Serial decoding bounds simultaneous FUSE reads. Developed thumbnails are kept on disk, and in memory up to 16 MB.
private actor PreviewLoader {
    static let shared = PreviewLoader()
    private let cache = NSCache<NSString, NSData>()
    private let store = ClipPreviewStore(directory: FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("mlv2Resolve/previews", isDirectory: true))
    init() {
        cache.totalCostLimit = 16 * 1024 * 1024
        let store = store
        Task.detached(priority: .background) { store.prune() }
    }

    /// Nothing is read from the mount.
    func cached(_ key: String) -> Data? {
        if let data = cache.object(forKey: key as NSString) { return data as Data }
        guard let data = store.read(key) else { return nil }
        cache.setObject(data as NSData, forKey: key as NSString, cost: data.count)
        return data
    }

    /// The image has its final proportions: Core Image applies the DNG's DefaultScale, only the GIF needs `squeeze`.
    func develop(_ key: String?, directory: URL, mlv: URL, squeeze: Int) -> Data? {
        // Rows scrolled away while waiting for their turn are skipped, so the visible ones come first.
        guard !Task.isCancelled else { return nil }
        for url in [ClipPreviewStore.frame(in: directory, mlv: mlv), directory.appendingPathComponent("_PREVIEW.gif")].compactMap({ $0 }) {
            guard let cg = url.pathExtension.lowercased() == "dng" ? rawThumbnail(url) : thumbnail(url, squeeze: squeeze) else { continue }
            let output = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil) else { continue }
            CGImageDestinationAddImage(destination, cg, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
            guard CGImageDestinationFinalize(destination) else { continue }
            let data = output as Data
            // The GIF is only a stand-in for a frame that could not be read this time.
            if let key, url.pathExtension.lowercased() == "dng" {
                cache.setObject(data as NSData, forKey: key as NSString, cost: data.count)
                store.write(data, key)
            }
            return data
        }
        return nil
    }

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

    private func thumbnail(_ url: URL, squeeze: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: Self.maxPixelSize, kCGImageSourceCreateThumbnailWithTransform: true] as CFDictionary) else { return nil }
        guard squeeze > 1 else { return image }
        let wide = CIImage(cgImage: image).transformed(by: CGAffineTransform(scaleX: CGFloat(squeeze), y: 1))
        return context.createCGImage(wide, from: wide.extent)
    }
}

struct ClipPreview: View {
    let clip: Clip
    let shoot: Shoot
    @ObservedObject var state: AppState
    @State private var image: NSImage?
    @State private var loading = true
    @State private var expanded = false
    @State private var hovering = false

    var body: some View {
        Button { if image != nil { expanded = true } } label: {
            ZStack {
                RoundedRectangle(cornerRadius: 9).fill(.black.opacity(0.8))
                if let image { Image(nsImage: image).resizable().aspectRatio(image.size.width / image.size.height, contentMode: .fit) }
                else if loading { ProgressView().controlSize(.small) }
                else { Image(systemName: "photo").foregroundStyle(.secondary) }
                if hovering && image != nil {
                    Color.black.opacity(0.35)
                    Image(systemName: "plus.magnifyingglass").font(.title3).foregroundStyle(.white)
                }
            }.frame(width: 96, height: 62).clipShape(RoundedRectangle(cornerRadius: 9)).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onContinuousHover { phase in
            switch phase {
            case .active: hovering = true; if image != nil { NSCursor.pointingHand.set() }
            case .ended: hovering = false; NSCursor.arrow.set()
            }
        }
        .help(image == nil ? "Preview unavailable" : "Enlarge Preview")
        .accessibilityLabel(Text("Preview of \(clip.name)"))
        .task(id: state.mounted.contains(GyroSyncCoordinator.key(of: shoot))) {
            guard state.mounted.contains(GyroSyncCoordinator.key(of: shoot)), let mlv = clip.files.first else {
                image = nil; loading = false
                return
            }
            loading = true
            let factor = await state.previewSqueeze(clip: clip, shoot: shoot)
            let files = clip.files
            let key = await Task.detached { ClipPreviewStore.key(files: files, squeeze: factor) }.value
            var data: Data?
            if let key { data = await PreviewLoader.shared.cached(key) }
            if data == nil, let dir = await state.previewDirectory(clip: clip, shoot: shoot) {
                data = await PreviewLoader.shared.develop(key, directory: dir, mlv: mlv, squeeze: factor)
            }
            guard !Task.isCancelled else { return }
            image = data.flatMap(NSImage.init(data:)); loading = false
        }
        .onDisappear { image = nil }
        .sheet(isPresented: $expanded) {
            VStack(spacing: 16) {
                HStack {
                    Text(verbatim: clip.name).font(.headline)
                    Spacer()
                    Button("Close") { expanded = false }.keyboardShortcut(.cancelAction)
                }
                if let image { Image(nsImage: image).resizable().aspectRatio(image.size.width / image.size.height, contentMode: .fit)
                    .frame(maxWidth: .infinity, maxHeight: 560).contentShape(Rectangle())
                    .onTapGesture { expanded = false }.help("Close") }
            }.padding(24).frame(width: 840)
        }
    }
}
