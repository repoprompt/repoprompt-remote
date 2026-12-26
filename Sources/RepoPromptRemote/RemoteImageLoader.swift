import Foundation
import Observation
import RepoPromptRemoteNetworking
import RepoPromptRemoteProtocol
import UIKit

@MainActor @Observable
final class RemoteImageLoader {
    @ObservationIgnored private var activeImageReads = 0
    @ObservationIgnored private var waitingImageReads: [(UUID, CheckedContinuation<Void, Error>)] = []
    @ObservationIgnored private let thumbnailDataCache: NSCache<NSString, NSData> = {
        let cache = NSCache<NSString, NSData>()
        cache.totalCostLimit = 8 * 1024 * 1024
        return cache
    }()
    @ObservationIgnored private let decodedThumbnailCache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.totalCostLimit = 16 * 1024 * 1024
        return cache
    }()
    @ObservationIgnored private var inFlightThumbnailData: [String: Task<Data, Error>] = [:]
    @ObservationIgnored private var inFlightDecodedThumbnails: [String: Task<UIImage, Error>] = [:]
    @ObservationIgnored private var inFlightOriginalData: [String: Task<Data, Error>] = [:]

    @ObservationIgnored private var currentGateway: (@MainActor () -> (any RemoteGatewayTransport)?)?
    @ObservationIgnored private var currentDesktopInstanceID: (@MainActor () -> String?)?

    deinit {
        inFlightThumbnailData.values.forEach { $0.cancel() }
        inFlightDecodedThumbnails.values.forEach { $0.cancel() }
        inFlightOriginalData.values.forEach { $0.cancel() }
    }

    func configure(
        currentGateway: @escaping @MainActor () -> (any RemoteGatewayTransport)?,
        currentDesktopInstanceID: @escaping @MainActor () -> String?
    ) {
        self.currentGateway = currentGateway
        self.currentDesktopInstanceID = currentDesktopInstanceID
    }

    func cachedThumbnailImage(sessionID: UUID, itemID: UUID, attachmentID: UUID) -> UIImage? {
        let key = cacheKey(desktop: currentDesktopInstanceID?(), sessionID: sessionID, itemID: itemID, attachmentID: attachmentID)
        return decodedThumbnailCache.object(forKey: key as NSString)
    }

    func thumbnailImage(sessionID: UUID, itemID: UUID, attachmentID: UUID) async throws -> UIImage {
        let desktop = currentDesktopInstanceID?()
        let key = cacheKey(desktop: desktop, sessionID: sessionID, itemID: itemID, attachmentID: attachmentID)
        if let cached = decodedThumbnailCache.object(forKey: key as NSString) {
            return cached
        }
        let task: Task<UIImage, Error>
        if let existing = inFlightDecodedThumbnails[key] {
            task = existing
        } else {
            let created = Task { [weak self] () throws -> UIImage in
                defer { self?.inFlightDecodedThumbnails[key] = nil }
                guard let self else { throw CancellationError() }
                let data = try await self.imageThumbnail(sessionID: sessionID, itemID: itemID, attachmentID: attachmentID)
                try Task.checkCancellation()
                let decoded = try await Task.detached(priority: .userInitiated) {
                    try Self.decodeImage(from: data)
                }.value
                try Task.checkCancellation()
                guard self.currentDesktopInstanceID?() == desktop else { throw CancellationError() }
                self.decodedThumbnailCache.setObject(decoded, forKey: key as NSString, cost: Self.estimatedImageCost(decoded))
                return decoded
            }
            inFlightDecodedThumbnails[key] = created
            task = created
        }
        let image = try await task.value
        try Task.checkCancellation()
        return image
    }

    func originalUIImage(sessionID: UUID, itemID: UUID, attachmentID: UUID) async throws -> UIImage {
        let data = try await originalImage(sessionID: sessionID, itemID: itemID, attachmentID: attachmentID)
        try Task.checkCancellation()
        let decoded = try await Task.detached(priority: .userInitiated) {
            try Self.decodeImage(from: data)
        }.value
        try Task.checkCancellation()
        return decoded
    }

    func imageThumbnail(sessionID: UUID, itemID: UUID, attachmentID: UUID) async throws -> Data {
        let desktop = currentDesktopInstanceID?()
        let key = cacheKey(desktop: desktop, sessionID: sessionID, itemID: itemID, attachmentID: attachmentID)
        if let cached = thumbnailDataCache.object(forKey: key as NSString) {
            return cached as Data
        }

        let task: Task<Data, Error>
        if let existing = inFlightThumbnailData[key] {
            task = existing
        } else {
            let created = Task { [weak self] () throws -> Data in
                defer { self?.inFlightThumbnailData[key] = nil }
                guard let self else { throw CancellationError() }
                let chunk = try await self.fetchImageChunk(
                    RemoteImageAttachmentRequest(
                        sessionID: sessionID,
                        itemID: itemID,
                        attachmentID: attachmentID,
                        variant: .thumbnail
                    ),
                    desktop: desktop
                )
                guard chunk.offset == 0, chunk.revision == nil,
                      chunk.totalBytes == chunk.bytes.count,
                      (1 ... RemoteImageAttachmentRequest.maxThumbnailBytes).contains(chunk.bytes.count)
                else { throw RemoteGatewayError.invalidResponse }
                try Task.checkCancellation()
                guard self.currentDesktopInstanceID?() == desktop else { throw CancellationError() }
                self.thumbnailDataCache.setObject(chunk.bytes as NSData, forKey: key as NSString, cost: chunk.bytes.count)
                return chunk.bytes
            }
            inFlightThumbnailData[key] = created
            task = created
        }
        let data = try await task.value
        try Task.checkCancellation()
        return data
    }

    func originalImage(sessionID: UUID, itemID: UUID, attachmentID: UUID) async throws -> Data {
        let desktop = currentDesktopInstanceID?()
        let key = "orig:\(cacheKey(desktop: desktop, sessionID: sessionID, itemID: itemID, attachmentID: attachmentID))"

        let task: Task<Data, Error>
        if let existing = inFlightOriginalData[key] {
            task = existing
        } else {
            let created = Task { [weak self] () throws -> Data in
                defer { self?.inFlightOriginalData[key] = nil }
                guard let self else { throw CancellationError() }
                var download = RemoteImageDownload()
                while !download.isComplete {
                    try Task.checkCancellation()
                    guard self.currentDesktopInstanceID?() == desktop else { throw CancellationError() }
                    let chunk = try await self.fetchImageChunk(
                        RemoteImageAttachmentRequest(
                            sessionID: sessionID,
                            itemID: itemID,
                            attachmentID: attachmentID,
                            variant: .original,
                            offset: download.bytes.count,
                            revision: download.revision
                        ),
                        desktop: desktop
                    )
                    try download.append(chunk)
                }
                try Task.checkCancellation()
                guard self.currentDesktopInstanceID?() == desktop else { throw CancellationError() }
                return download.bytes
            }
            inFlightOriginalData[key] = created
            task = created
        }
        let data = try await task.value
        try Task.checkCancellation()
        return data
    }

    func clearCache() {
        inFlightThumbnailData.values.forEach { $0.cancel() }
        inFlightDecodedThumbnails.values.forEach { $0.cancel() }
        inFlightOriginalData.values.forEach { $0.cancel() }
        inFlightThumbnailData.removeAll()
        inFlightDecodedThumbnails.removeAll()
        inFlightOriginalData.removeAll()
        thumbnailDataCache.removeAllObjects()
        decodedThumbnailCache.removeAllObjects()
    }

    private func cacheKey(desktop: String?, sessionID: UUID, itemID: UUID, attachmentID: UUID) -> String {
        "\(desktop ?? ""):\(sessionID):\(itemID):\(attachmentID)"
    }

    private func fetchImageChunk(
        _ request: RemoteImageAttachmentRequest,
        desktop: String?
    ) async throws -> RemoteImageAttachmentChunk {
        for delay in [Duration.zero, .milliseconds(250), .milliseconds(750)] {
            try await Task.sleep(for: delay)
            guard currentDesktopInstanceID?() == desktop else { throw CancellationError() }
            do {
                guard let gateway = currentGateway?() else { throw RemotePairingError.unavailableDesktop }
                return try await withImageReadSlot { try await gateway.imageAttachment(request) }
            } catch {
                if delay == .milliseconds(750) || RemoteErrorClassification.isExpectedCancellation(error) { throw error }
                if case let RemoteGatewayError.requestRejected(response) = error, response.retryable != true { throw error }
            }
        }
        throw RemoteGatewayError.imageUnavailable
    }

    /// Leave room on the shared Iroh connection for transcript and control RPCs when many photos appear together.
    private func withImageReadSlot<Result>(_ read: () async throws -> Result) async throws -> Result {
        if activeImageReads < 3 {
            activeImageReads += 1
        } else {
            let id = UUID()
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    if Task.isCancelled {
                        continuation.resume(throwing: CancellationError())
                    } else {
                        waitingImageReads.append((id, continuation))
                    }
                }
            } onCancel: {
                Task { @MainActor in
                    guard let index = self.waitingImageReads.firstIndex(where: { $0.0 == id }) else { return }
                    self.waitingImageReads.remove(at: index).1.resume(throwing: CancellationError())
                }
            }
        }
        defer {
            if waitingImageReads.isEmpty {
                activeImageReads -= 1
            } else {
                waitingImageReads.removeFirst().1.resume()
            }
        }
        try Task.checkCancellation()
        return try await read()
    }

    private nonisolated static func decodeImage(from data: Data) throws -> UIImage {
        guard let image = UIImage(data: data) else {
            throw RemoteGatewayError.invalidResponse
        }
        return image.preparingForDisplay() ?? image
    }

    private static func estimatedImageCost(_ image: UIImage) -> Int {
        let width = Int(image.size.width * image.scale)
        let height = Int(image.size.height * image.scale)
        return max(1, width * height * 4)
    }
}
