import Foundation
import ImageIO
import Vision

/// Reads the text out of copied images, so a screenshot can be found by what
/// it shows. On-device Vision only; nothing leaves the machine.
///
/// The result is sealed into the database like every other field and lives in
/// the clear only in the search haystack. Screenshots of the credential
/// folders get read too, so this text must never reach a log.
final class ImageText {
    private let store: Store
    private let blobs: BlobStore
    private var running = false

    /// Called on the main thread after a batch lands, so an open bar can
    /// search the new text right away.
    var onUpdate: (() -> Void)?

    init(store: Store, blobs: BlobStore) {
        self.store = store
        self.blobs = blobs
    }

    /// Reads whatever images are still unread, a batch at a time. Main thread
    /// only: the store is touched here and in the completion, never from the
    /// background queue.
    func catchUp() {
        guard !running else { return }
        let batchSize = 20
        guard let pending = try? store.imagesNeedingText(limit: batchSize), !pending.isEmpty else { return }
        running = true

        DispatchQueue.global(qos: .utility).async { [blobs] in
            // An unreadable blob is recorded as "no text" rather than skipped,
            // or it would be retried on every capture forever.
            let results = pending.map { entry in
                (entry.id, (try? blobs.read(entry.blobPath)).map(Self.recognize) ?? "")
            }
            DispatchQueue.main.async {
                for (id, text) in results { try? self.store.setImageText(id: id, text: text) }
                self.running = false
                self.onUpdate?()
                if pending.count == batchSize { self.catchUp() }
            }
        }
    }

    static func recognize(_ data: Data) -> String {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else { return "" }

        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["pt-BR", "en-US"]
        request.usesLanguageCorrection = true
        try? VNImageRequestHandler(cgImage: image).perform([request])
        return (request.results ?? [])
            .compactMap { $0.topCandidates(1).first?.string }
            .joined(separator: "\n")
    }
}
