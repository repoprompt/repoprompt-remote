import CoreTransferable
import CryptoKit
import ImageIO
import PhotosUI
import RepoPromptRemoteProtocol
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct RemoteDraftAttachment: Identifiable, Sendable {
    let id: UUID
    let name: String
    let bytes: Data
    let thumbnail: Data?
    let contentHash: Data

    init(
        id: UUID = UUID(),
        name: String,
        bytes: Data,
        thumbnail: Data?,
        contentHash: Data? = nil
    ) {
        self.id = id
        self.name = name
        self.bytes = bytes
        self.thumbnail = thumbnail
        self.contentHash = contentHash ?? RemoteAttachmentDeduplicator.contentHash(of: bytes)
    }

    func renamed(_ newName: String) -> Self {
        Self(id: id, name: newName, bytes: bytes, thumbnail: thumbnail, contentHash: contentHash)
    }

    static func read(_ url: URL, name: String? = nil) throws -> Self {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }

        var coordinatorError: NSError?
        var readResult: Result<Self, Error>?
        let coordinator = NSFileCoordinator()
        coordinator.coordinate(readingItemAt: url, options: [], error: &coordinatorError) { coordinatedURL in
            readResult = Result {
                try readCoordinated(coordinatedURL, fallbackName: name ?? url.lastPathComponent)
            }
        }
        if let coordinatorError {
            throw coordinatorError
        }
        guard let readResult else {
            throw RemoteAttachmentPickerError.notAFile
        }
        return try readResult.get()
    }

    private static func readCoordinated(_ url: URL, fallbackName: String) throws -> Self {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true else {
            throw RemoteAttachmentPickerError.notAFile
        }
        if let size = values.fileSize, size > RemoteAttachmentLimits.maxFileBytes {
            throw RemoteAttachmentPickerError.tooLarge(fallbackName)
        }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var bytes = Data()
        while let chunk = try handle.read(upToCount: 256 * 1024), !chunk.isEmpty {
            guard bytes.count + chunk.count <= RemoteAttachmentLimits.maxFileBytes else {
                throw RemoteAttachmentPickerError.tooLarge(fallbackName)
            }
            bytes.append(chunk)
        }
        return Self(name: fallbackName, bytes: bytes, thumbnail: imageThumbnail(bytes))
    }

    private static func imageThumbnail(_ data: Data) -> Data? {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, options),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: 160
              ] as CFDictionary)
        else { return nil }
        return UIImage(cgImage: image).jpegData(compressionQuality: 0.8)
    }
}

enum RemoteAttachmentNaming {
    private static let genericStems: Set<String> = ["photo", "image", "img", "temp", "tmp"]

    static func initialPhotoName(for url: URL) -> String {
        let ext = url.pathExtension
        let stem = url.deletingPathExtension().lastPathComponent
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let isGeneric = stem.isEmpty
            || UUID(uuidString: stem) != nil
            || genericStems.contains(stem.lowercased())
        if isGeneric {
            return ext.isEmpty ? "Photo" : "Photo.\(ext)"
        }
        return url.lastPathComponent
    }

    static func uniquePhotoFileName(for candidate: String, existingNames: Set<String>) -> String {
        let nsName = candidate as NSString
        let ext = nsName.pathExtension
        let stem = ext.isEmpty ? candidate : nsName.deletingPathExtension
        let lowerStem = stem.lowercased()

        if genericStems.contains(lowerStem) {
            var index = 1
            while true {
                let numbered = ext.isEmpty ? "Photo-\(index)" : "Photo-\(index).\(ext)"
                if !existingNames.contains(numbered) {
                    return numbered
                }
                index += 1
            }
        }

        if !existingNames.contains(candidate) {
            return candidate
        }
        var index = 2
        while true {
            let numbered = ext.isEmpty ? "\(stem)-\(index)" : "\(stem)-\(index).\(ext)"
            if !existingNames.contains(numbered) {
                return numbered
            }
            index += 1
        }
    }
}

enum RemoteAttachmentDeduplicator {
    static func contentHash(of data: Data) -> Data {
        Data(SHA256.hash(data: data))
    }

    static func matchingDuplicate(
        of candidate: RemoteDraftAttachment,
        in existing: [RemoteDraftAttachment],
        requireMatchingName: Bool = true
    ) -> RemoteDraftAttachment? {
        existing.first { item in
            item.bytes.count == candidate.bytes.count
                && (!requireMatchingName || item.name == candidate.name)
                && item.contentHash == candidate.contentHash
        }
    }

    static func isDuplicate(
        _ candidate: RemoteDraftAttachment,
        in existing: [RemoteDraftAttachment],
        requireMatchingName: Bool = true
    ) -> Bool {
        matchingDuplicate(of: candidate, in: existing, requireMatchingName: requireMatchingName) != nil
    }

    static func deduplicating(
        _ candidates: [RemoteDraftAttachment],
        against existing: [RemoteDraftAttachment] = [],
        requireMatchingName: Bool = true
    ) -> [RemoteDraftAttachment] {
        var accepted = existing
        var result: [RemoteDraftAttachment] = []
        for candidate in candidates {
            guard !isDuplicate(candidate, in: accepted, requireMatchingName: requireMatchingName) else {
                continue
            }
            accepted.append(candidate)
            result.append(candidate)
        }
        return result
    }
}

@MainActor
final class RemoteDraftThumbnailCache {
    static let shared = RemoteDraftThumbnailCache()

    private let cache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 64
        cache.totalCostLimit = 4 * 1024 * 1024
        return cache
    }()

    func cachedImage(for id: UUID) -> UIImage? {
        cache.object(forKey: id.uuidString as NSString)
    }

    func decodeIfNeeded(id: UUID, data: Data) async -> UIImage? {
        if let cached = cachedImage(for: id) {
            return cached
        }
        let decoded = await Task.detached(priority: .userInitiated) { () -> UIImage? in
            guard let image = UIImage(data: data) else { return nil }
            return image.preparingForDisplay() ?? image
        }.value
        guard !Task.isCancelled, let decoded else { return nil }
        let cost = max(1, Int(decoded.size.width * decoded.scale * decoded.size.height * decoded.scale) * 4)
        cache.setObject(decoded, forKey: id.uuidString as NSString, cost: cost)
        return decoded
    }
}

private struct RemotePickedPhoto: Transferable {
    let attachment: RemoteDraftAttachment

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .image) { file in
            let name = RemoteAttachmentNaming.initialPhotoName(for: file.file)
            return Self(attachment: try RemoteDraftAttachment.read(file.file, name: name))
        }
    }
}

enum RemoteAttachmentPickerError: LocalizedError {
    case notAFile
    case tooLarge(String)
    case tooMany
    case totalLimit
    case draftLimit
    case unavailablePhoto
    case duplicate(String)

    var errorDescription: String? {
        switch self {
        case .notAFile: "Select a regular file."
        case let .tooLarge(name): "\(name) exceeds the 20 MB limit."
        case .tooMany: "Attach up to 10 files per message."
        case .totalLimit: "Attachments exceed the 50 MB limit for one message."
        case .draftLimit: "Remove attachments from another draft before adding more files."
        case .unavailablePhoto: "Photos could not provide this image."
        case let .duplicate(name): "\(name) is already attached."
        }
    }
}

struct RemoteAttachmentPicker: View {
    let draft: RemoteComposerDraft
    let buttonHeight: CGFloat
    let isEnabled: Bool
    let onError: (String) -> Void

    @State private var showsFiles = false
    @State private var showsPhotos = false
    @State private var photos: [PhotosPickerItem] = []

    var body: some View {
        Menu {
            Button { showsPhotos = true } label: { Label("Photo Library", systemImage: "photo.on.rectangle") }
            Button { showsFiles = true } label: { Label("Browse Files", systemImage: "folder") }
        } label: {
            Group {
                if draft.isLoading {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "plus").font(.footnote.weight(.semibold))
                }
            }
            .frame(width: buttonHeight, height: buttonHeight)
            .foregroundStyle(Color.remoteWarmOrange)
            .background(Color.remoteWarmOrange.opacity(0.12), in: Circle())
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled || draft.isLoading || draft.files.count >= RemoteAttachmentLimits.maxCount)
        .accessibilityLabel(draft.isLoading ? "Loading attachments" : "Attach files or photos")
        .fileImporter(isPresented: $showsFiles, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            switch result {
            case let .success(urls):
                Task {
                    await draft.load(urls, read: { url in
                        let attachment = try await Task.detached(priority: .userInitiated) {
                            try RemoteDraftAttachment.read(url)
                        }.value
                        if let existing = RemoteAttachmentDeduplicator.matchingDuplicate(
                            of: attachment,
                            in: draft.files,
                            requireMatchingName: true
                        ) {
                            throw RemoteAttachmentPickerError.duplicate(existing.name)
                        }
                        return attachment
                    }, onError: onError)
                }
            case let .failure(error):
                onError(error.localizedDescription)
            }
        }
        .photosPicker(
            isPresented: $showsPhotos,
            selection: $photos,
            maxSelectionCount: max(1, RemoteAttachmentLimits.maxCount - draft.files.count),
            matching: .images,
            preferredItemEncoding: .compatible
        )
        .onChange(of: photos) { _, items in
            guard !items.isEmpty else { return }
            photos = []
            Task {
                await draft.load(items, read: { item in
                    guard let photo = try await item.loadTransferable(type: RemotePickedPhoto.self) else {
                        throw RemoteAttachmentPickerError.unavailablePhoto
                    }
                    if let existing = RemoteAttachmentDeduplicator.matchingDuplicate(
                        of: photo.attachment,
                        in: draft.files,
                        requireMatchingName: false
                    ) {
                        throw RemoteAttachmentPickerError.duplicate(existing.name)
                    }
                    let uniqueName = RemoteAttachmentNaming.uniquePhotoFileName(
                        for: photo.attachment.name,
                        existingNames: Set(draft.files.map(\.name))
                    )
                    return photo.attachment.renamed(uniqueName)
                }, onError: onError)
            }
        }
    }
}

struct RemoteAttachmentDraftStrip: View {
    let draft: RemoteComposerDraft
    let isSending: Bool
    @ScaledMetric(relativeTo: .caption) private var chipTextMaxWidth: CGFloat = 132
    @ScaledMetric(relativeTo: .caption) private var thumbnailSize: CGFloat = 26

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            if isSending {
                ProgressView("Sending attachments…")
                    .font(.caption)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            ScrollView(.horizontal) {
                HStack(spacing: 4) {
                    ForEach(draft.files) { file in
                        HStack(spacing: 4) {
                            if let data = file.thumbnail {
                                RemoteDraftAttachmentThumbnailView(
                                    attachmentID: file.id,
                                    thumbnailData: data,
                                    size: thumbnailSize
                                )
                            } else {
                                Image(systemName: "doc")
                                    .accessibilityHidden(true)
                            }
                            Text(file.name)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .frame(maxWidth: chipTextMaxWidth, alignment: .leading)
                            Button { draft.remove(file.id) } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .frame(minWidth: 44, minHeight: 44)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Remove \(file.name)")
                        }
                        .font(.caption)
                        .padding(.leading, 6)
                        .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
                    }
                }
            }
            .scrollIndicators(.hidden)
            .disabled(isSending)
        }
    }
}

private struct RemoteDraftAttachmentThumbnailView: View {
    let attachmentID: UUID
    let thumbnailData: Data
    let size: CGFloat

    @State private var image: UIImage?

    private var displayImage: UIImage? {
        image ?? RemoteDraftThumbnailCache.shared.cachedImage(for: attachmentID)
    }

    var body: some View {
        Group {
            if let displayImage {
                Image(uiImage: displayImage)
                    .resizable()
                    .scaledToFill()
            } else {
                Image(systemName: "photo")
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: size, height: size)
        .clipped()
        .clipShape(.rect(cornerRadius: 5))
        .accessibilityHidden(true)
        .task(id: attachmentID) {
            guard displayImage == nil else { return }
            image = await RemoteDraftThumbnailCache.shared.decodeIfNeeded(id: attachmentID, data: thumbnailData)
        }
    }
}
