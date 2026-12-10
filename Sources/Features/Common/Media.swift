import SwiftUI
import PhotosUI
import Photos
import UniformTypeIdentifiers

/// Turning picked photos, files and drops into `PhotoAsset`s. Decoding happens off the main thread.
enum MediaImport {
    static let maxBatch = 30

    static func asset(from item: PhotosPickerItem, index: Int) async -> PhotoAsset? {
        guard let data = try? await item.loadTransferable(type: Data.self) else { return nil }
        return await Task.detached(priority: .userInitiated) {
            PhotoAsset.from(data: data, title: index == 0 ? "Photo" : "Photo \(index + 1)")
        }.value
    }

    static func assets(from items: [PhotosPickerItem]) async -> (assets: [PhotoAsset], failed: Int) {
        var assets: [PhotoAsset] = []
        var failed = 0
        for (index, item) in items.prefix(maxBatch).enumerated() {
            if let asset = await asset(from: item, index: index) { assets.append(asset) } else { failed += 1 }
        }
        return (assets, failed)
    }

    /// A file chosen in the Files app.
    static func asset(fromFile url: URL) async -> PhotoAsset? {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        guard size <= PhotoAsset.maxFileBytes, let data = try? Data(contentsOf: url) else { return nil }
        let title = url.deletingPathExtension().lastPathComponent
        return await Task.detached(priority: .userInitiated) { PhotoAsset.from(data: data, title: title) }.value
    }

    /// The first `maxBatch` files; `skipped` counts the ones past the limit, so Home can say they were left out.
    static func assets(fromFiles urls: [URL]) async -> (assets: [PhotoAsset], failed: Int, skipped: Int) {
        var assets: [PhotoAsset] = []
        var failed = 0
        for url in urls.prefix(maxBatch) {
            if let asset = await asset(fromFile: url) { assets.append(asset) } else { failed += 1 }
        }
        return (assets, failed, max(0, urls.count - maxBatch))
    }

    /// Photos dropped on the window (iPad drag and drop): the first `maxBatch` items, as for Files.
    static func assets(fromDrop providers: [NSItemProvider]) async -> (assets: [PhotoAsset], failed: Int, skipped: Int) {
        var assets: [PhotoAsset] = []
        let considered = providers.prefix(maxBatch)
        for (index, provider) in considered.enumerated() {
            guard provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) else { continue }
            let data: Data? = await withCheckedContinuation { continuation in
                _ = provider.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { data, _ in
                    continuation.resume(returning: data)
                }
            }
            guard let data else { continue }
            let title = provider.suggestedName ?? (index == 0 ? "Photo" : "Photo \(index + 1)")
            if let asset = await Task.detached(priority: .userInitiated, operation: { PhotoAsset.from(data: data, title: title) }).value {
                assets.append(asset)
            }
        }
        return (assets, considered.count - assets.count, max(0, providers.count - maxBatch))
    }

    /// The alert Home shows after an import that left photos out: (title, message), or nil when all opened.
    static func importNotice(failed: Int, skipped: Int) -> (title: String, message: String)? {
        var lines: [String] = []
        if failed > 0 {
            lines.append(failed == 1
                ? "One file is not a photo Clarivo can read (JPEG, HEIC, PNG and most camera formats work)."
                : "\(failed) files are not photos Clarivo can read (JPEG, HEIC, PNG and most camera formats work).")
        }
        if skipped > 0 {
            lines.append("Clarivo opens up to \(maxBatch) photos at a time, so "
                + (skipped == 1 ? "1 photo was left out." : "\(skipped) photos were left out.")
                + " Open them in another batch.")
        }
        guard !lines.isEmpty else { return nil }
        return (failed > 0 ? "Some files could not be opened" : "Up to \(maxBatch) photos at a time", lines.joined(separator: " "))
    }
}

enum LibrarySaver {
    enum SaveError: Error { case denied, failed }

    /// True when Clarivo may add to the library. Asks the system the first time.
    static func ensureAccess() async -> Bool {
        switch PHPhotoLibrary.authorizationStatus(for: .addOnly) {
        case .authorized, .limited:
            return true
        case .notDetermined:
            let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
            return status == .authorized || status == .limited
        default:
            return false
        }
    }

    static func save(_ items: [ExportItem]) async throws {
        let status = PHPhotoLibrary.authorizationStatus(for: .addOnly)
        guard status == .authorized || status == .limited else { throw SaveError.denied }
        let entries = items.map { ($0.url, $0.utType.identifier) }
        try await PHPhotoLibrary.shared().performChanges {
            for (url, identifier) in entries {
                let request = PHAssetCreationRequest.forAsset()
                let options = PHAssetResourceCreationOptions()
                options.uniformTypeIdentifier = identifier
                options.shouldMoveFile = false
                request.addResource(with: .photo, fileURL: url, options: options)
            }
        }
    }
}

/// The system share sheet. `onFinish(completed)` runs when it closes for any reason.
struct ShareSheet: UIViewControllerRepresentable {
    let urls: [URL]
    var onFinish: (Bool) -> Void = { _ in }

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: urls, applicationActivities: nil)
        controller.completionWithItemsHandler = { _, completed, _, _ in onFinish(completed) }
        return controller
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

/// "Save to Files": the system document picker in export mode. `onFinish(saved)`.
struct FilesExporter: UIViewControllerRepresentable {
    let urls: [URL]
    var onFinish: (Bool) -> Void = { _ in }

    func makeCoordinator() -> Coordinator { Coordinator(onFinish: onFinish) }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forExporting: urls, asCopy: true)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onFinish: (Bool) -> Void
        init(onFinish: @escaping (Bool) -> Void) { self.onFinish = onFinish }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) { onFinish(true) }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { onFinish(false) }
    }
}

/// Plain wording for sizes.
enum CVFormat {
    static func bytes(_ count: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(count), countStyle: .file)
    }

    static func pixels(_ size: PixelSize) -> String {
        "\(size.width) × \(size.height)"
    }

    static func megapixels(_ size: PixelSize) -> String {
        let mp = size.megapixels
        return mp >= 10 ? String(format: "%.0f MP", mp) : String(format: "%.1f MP", mp)
    }
}
