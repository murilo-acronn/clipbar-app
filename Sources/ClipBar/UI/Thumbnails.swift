import AppKit
import ImageIO
import SwiftUI

/// Card-sized thumbnails, cached, built off the main thread.
///
/// Deliberately downscales on the way in: the PRINTS pinboard holds 2560×1080
/// screenshots, and holding twenty of those at full size just to draw them at
/// 176pt wide would cost hundreds of megabytes for nothing.
///
/// Built in the background because search made the cost visible: every
/// keystroke brings different cards on screen, and each uncached screenshot
/// was read, decrypted, decoded at full size and redrawn on the main thread —
/// typing stalled behind it. The cache itself is only touched from main.
@MainActor
enum Thumbnails {
    private static var cache: [String: NSImage] = [:]
    private static var insertionOrder: [String] = []
    private static let maxEntries = 300
    nonisolated private static let maxPixels = 472  // longest side, 2x for Retina

    static var blobs: BlobStore?

    static func cached(_ key: String) -> NSImage? { cache[key] }

    static func blobKey(_ path: String) -> String { path }

    /// Files are stored by path, not copied into the blob store, so their preview
    /// has to come off disk. Keyed apart from blob paths to avoid a collision.
    static func fileKey(_ path: String) -> String { "file:" + path }

    static func load(blob path: String) async -> NSImage? {
        let blobs = blobs
        return await load(key: blobKey(path)) {
            (try? blobs?.read(path)).flatMap(downscale)
        }
    }

    static func load(file path: String) async -> NSImage? {
        await load(key: fileKey(path)) {
            (try? Data(contentsOf: URL(fileURLWithPath: path))).flatMap(downscale)
        }
    }

    /// Cheap enough for a view body: decides between a picture and a file list
    /// without reading the file.
    static func isImageFile(_ path: String) -> Bool {
        imageExtensions.contains((path as NSString).pathExtension.lowercased())
            && FileManager.default.fileExists(atPath: path)
    }

    private static let imageExtensions: Set<String> = [
        "png", "jpg", "jpeg", "gif", "tiff", "tif", "bmp", "heic", "heif", "webp",
    ]

    static func clear() {
        cache.removeAll()
        insertionOrder.removeAll()
    }

    private static func load(key: String, _ make: @escaping () -> NSImage?) async -> NSImage? {
        if let cached = cache[key] { return cached }
        let image = await Task.detached(priority: .userInitiated, operation: make).value
        if let image { store(image, for: key) }
        return image
    }

    private static func store(_ image: NSImage, for key: String) {
        if cache[key] == nil { insertionOrder.append(key) }
        cache[key] = image

        let overflow = cache.count - maxEntries
        guard overflow > 0 else { return }
        for expired in insertionOrder.prefix(overflow) { cache.removeValue(forKey: expired) }
        insertionOrder.removeFirst(overflow)
    }

    /// ImageIO decodes straight to the small size instead of decoding the
    /// whole screenshot and redrawing it, and is safe off the main thread.
    nonisolated private static func downscale(_ data: Data) -> NSImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: maxPixels,
              ] as CFDictionary)
        else { return nil }
        return NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
    }
}

/// A thumbnail that never blocks the card it sits in: cached ones show at
/// once, the rest get a placeholder until the background load lands.
struct AsyncThumbnail<Fallback: View>: View {
    let key: String
    var contentMode: ContentMode = .fit
    var maxHeight: CGFloat = .infinity
    let load: () async -> NSImage?
    @ViewBuilder let fallback: () -> Fallback

    @State private var image: NSImage?
    @State private var failed = false

    var body: some View {
        Group {
            if let image = image ?? Thumbnails.cached(key) {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: contentMode)
                    .frame(maxWidth: .infinity, maxHeight: maxHeight)
                    .clipped()
                    .clipShape(RoundedRectangle(cornerRadius: 5))
            } else if failed {
                fallback()
            } else {
                RoundedRectangle(cornerRadius: 5)
                    .fill(.quaternary)
                    .frame(maxWidth: .infinity, maxHeight: maxHeight)
            }
        }
        .task(id: key) {
            if let cached = Thumbnails.cached(key) { image = cached; return }
            image = nil
            failed = false
            image = await load()
            failed = image == nil
        }
    }
}
