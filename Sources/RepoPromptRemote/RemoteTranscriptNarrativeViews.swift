import ImageIO
import RepoPromptRemoteNetworking
import RepoPromptRemoteProtocol
import SwiftUI
import UIKit

enum RemoteTranscriptPhotoLayout {
    static func maxBounds(for dynamicTypeSize: DynamicTypeSize) -> CGSize {
        let scale: CGFloat = switch dynamicTypeSize {
        case ...DynamicTypeSize.large: 1.0
        case .xLarge: 1.08
        case .xxLarge: 1.15
        case .xxxLarge: 1.22
        default: 1.35
        }
        return CGSize(width: round(240 * scale), height: round(220 * scale))
    }

    static func placeholderSize(for dynamicTypeSize: DynamicTypeSize) -> CGSize {
        let bounds = maxBounds(for: dynamicTypeSize)
        return CGSize(width: min(bounds.width, 204), height: min(bounds.height, 144))
    }

    /// Computes an aspect-ratio-preserving display size bounded by `maxBounds`,
    /// safely handling zero, negative, or non-finite dimensions without division by zero.
    static func fittedSize(for imageSize: CGSize, maxBounds: CGSize) -> CGSize {
        let safeMaxWidth = maxBounds.width.isFinite && maxBounds.width > 0 ? maxBounds.width : 240
        let safeMaxHeight = maxBounds.height.isFinite && maxBounds.height > 0 ? maxBounds.height : 220
        guard imageSize.width.isFinite, imageSize.height.isFinite,
              imageSize.width > 0, imageSize.height > 0
        else {
            return CGSize(width: min(safeMaxWidth, 160), height: min(safeMaxHeight, 120))
        }
        let scale = min(safeMaxWidth / imageSize.width, safeMaxHeight / imageSize.height)
        return CGSize(
            width: max(1, imageSize.width * scale),
            height: max(1, imageSize.height * scale)
        )
    }
}

struct RemoteNarrativeRow: View {
    let sessionID: UUID
    let item: RemoteTranscriptItem
    let semantic: RemoteTranscriptSemanticKind

    private var isUser: Bool { semantic == .userRequest }
    private var isSummary: Bool { semantic == .summary }
    private var isPreamble: Bool { semantic == .assistantPreamble }

    var body: some View {
        HStack(alignment: .top, spacing: 5) {
            if isUser { Spacer(minLength: 36) }
            VStack(alignment: isUser ? .trailing : .leading, spacing: 2) {
                if isUser || isSummary {
                    HStack(spacing: 6) {
                        if isSummary {
                            Image(systemName: "text.append")
                                .font(.caption2.weight(.bold))
                                .foregroundStyle(Color.remoteWarmOrange)
                                .accessibilityHidden(true)
                        }
                        Text(isUser ? "You" : "Conversation summary")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(.secondary)
                    }
                }

                if let text = item.text, !text.isEmpty {
                    RemoteMarkdownText(
                        markdown: text,
                        textColor: isPreamble ? .secondaryLabel : .label
                    )
                    .padding(.horizontal, isUser ? 9 : 1)
                    .padding(.vertical, isUser ? 6 : 1)
                    .background(
                        isUser ? Color.remoteUserBubble : Color.remoteChatBackground,
                        in: RoundedRectangle(cornerRadius: remoteTranscriptBubbleRadius, style: .continuous)
                    )
                }

                RemoteTranscriptAttachments(sessionID: sessionID, item: item, alignment: isUser ? .trailing : .leading)
                Text(item.timestamp, style: .time)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .overlay(alignment: .topLeading) {
                if !isUser && !isSummary {
                    Color.clear
                        .frame(width: 1, height: 1)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("Assistant")
                        .accessibilitySortPriority(1)
                }
            }
            .accessibilityElement(children: .contain)
            if !isUser { Spacer(minLength: 18) }
        }
    }
}

struct RemoteTranscriptAttachments: View {
    let sessionID: UUID
    let item: RemoteTranscriptItem
    var alignment: Alignment = .leading

    var body: some View {
        ForEach(item.attachments ?? []) { attachment in
            if attachment.isImage {
                RemoteTranscriptPhoto(sessionID: sessionID, itemID: item.id, attachment: attachment, alignment: alignment)
            } else {
                Label(attachment.name, systemImage: "doc")
                    .padding(7)
                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 9))
            }
        }
        .font(.caption)
    }
}

struct RemoteTranscriptPhoto: View {
    @Environment(RemoteImageLoader.self) private var imageLoader
    @Environment(RemoteConnectionSupervisor.self) private var connectionSupervisor
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    let sessionID: UUID
    let itemID: UUID
    let attachment: RemoteTranscriptAttachment
    let alignment: Alignment

    @State private var thumbnail: UIImage?
    @State private var failed = false
    @State private var retry = 0
    @State private var showsOriginal = false

    private var displayThumbnail: UIImage? {
        thumbnail ?? imageLoader.cachedThumbnailImage(sessionID: sessionID, itemID: itemID, attachmentID: attachment.id)
    }

    var body: some View {
        let maxBounds = RemoteTranscriptPhotoLayout.maxBounds(for: dynamicTypeSize)
        let placeholder = RemoteTranscriptPhotoLayout.placeholderSize(for: dynamicTypeSize)
        Group {
            if let image = displayThumbnail {
                let fitted = RemoteTranscriptPhotoLayout.fittedSize(for: image.size, maxBounds: maxBounds)
                Button {
                    showsOriginal = true
                } label: {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                        .frame(width: fitted.width, height: fitted.height)
                        .clipShape(.rect(cornerRadius: remoteTranscriptBubbleRadius))
                        .frame(minWidth: 44, minHeight: 44, alignment: alignment)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(attachment.name)
                .accessibilityHint("Opens the image")
            } else {
                Group {
                    if failed {
                        Button {
                            failed = false
                            retry += 1
                        } label: {
                            Label("Retry preview", systemImage: "arrow.clockwise")
                                .frame(minWidth: 44, minHeight: 44)
                        }
                        .accessibilityHint(attachment.name)
                    } else {
                        ProgressView()
                            .accessibilityLabel("Loading \(attachment.name)")
                    }
                }
                .frame(width: placeholder.width, height: placeholder.height)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: remoteTranscriptBubbleRadius))
            }
        }
        .frame(maxWidth: maxBounds.width, alignment: alignment)
        .task(id: LoadIdentity(connection: connectionSupervisor.connectionState, retry: retry)) {
            await loadThumbnail()
        }
        .fullScreenCover(isPresented: $showsOriginal) {
            RemoteFullImageViewer(
                attachment: attachment,
                thumbnail: displayThumbnail,
                load: {
                    try await imageLoader.originalImage(
                        sessionID: sessionID,
                        itemID: itemID,
                        attachmentID: attachment.id
                    )
                }
            )
        }
    }

    private func loadThumbnail() async {
        if let cached = imageLoader.cachedThumbnailImage(sessionID: sessionID, itemID: itemID, attachmentID: attachment.id) {
            if thumbnail !== cached { thumbnail = cached }
            return
        }
        guard thumbnail == nil else { return }
        guard connectionSupervisor.connectionState == .connected else { return }
        failed = false
        do {
            let decoded = try await imageLoader.thumbnailImage(
                sessionID: sessionID,
                itemID: itemID,
                attachmentID: attachment.id
            )
            try Task.checkCancellation()
            thumbnail = decoded
        } catch {
            if !Task.isCancelled { failed = true }
        }
    }

    private struct LoadIdentity: Equatable {
        let connection: RemoteAppModel.ConnectionState
        let retry: Int
    }
}

struct RemoteFullImageViewer: View {
    @Environment(\.dismiss) private var dismiss
    let attachment: RemoteTranscriptAttachment
    let thumbnail: UIImage?
    let load: () async throws -> Data
    @State private var image: UIImage?
    @State private var failure: String?
    @State private var retry = 0
    @State private var zoom: CGFloat = 1
    @GestureState private var magnification: CGFloat = 1

    var body: some View {
        NavigationStack {
            GeometryReader { geometry in
                ZStack {
                    Color(uiColor: .systemBackground).ignoresSafeArea()
                    if let image {
                        let scale = min(max(zoom * magnification, 1), 5)
                        ScrollView([.horizontal, .vertical], showsIndicators: false) {
                            Image(uiImage: image)
                                .resizable()
                                .scaledToFit()
                                .clipShape(.rect(cornerRadius: remoteTranscriptBubbleRadius))
                                .frame(width: geometry.size.width * scale, height: geometry.size.height * scale)
                                .accessibilityLabel(attachment.name)
                        }
                        .defaultScrollAnchor(.center)
                        .simultaneousGesture(MagnifyGesture()
                            .updating($magnification) { gesture, value, _ in value = gesture.magnification }
                            .onEnded { gesture in zoom = min(max(zoom * gesture.magnification, 1), 5) })
                    } else {
                        if let thumbnail {
                            Image(uiImage: thumbnail)
                                .resizable()
                                .scaledToFit()
                                .clipShape(.rect(cornerRadius: remoteTranscriptBubbleRadius))
                                .padding(12)
                                .accessibilityHidden(true)
                        }
                        VStack {
                            if let failure {
                                Text(failure).multilineTextAlignment(.center)
                                Button("Retry") { retry += 1 }.buttonStyle(.borderedProminent)
                            } else {
                                ProgressView("Loading full image…")
                            }
                        }
                        .padding(14)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: remoteTranscriptBubbleRadius))
                    }
                }
            }
            .navigationTitle(attachment.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .task(id: retry) {
            failure = nil
            do {
                let bytes = try await load()
                let worker = Task.detached(priority: .userInitiated) { Self.decodedImage(bytes) }
                let decoded = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
                try Task.checkCancellation()
                guard let decoded else { throw RemoteGatewayError.invalidResponse }
                image = decoded
            } catch {
                guard !Task.isCancelled else { return }
                failure = error.localizedDescription
            }
        }
    }

    private nonisolated static func decodedImage(_ bytes: Data) -> UIImage? {
        guard !Task.isCancelled,
              let source = CGImageSourceCreateWithData(bytes as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let pixels = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: 4096
              ] as CFDictionary)
        else { return nil }
        return UIImage(cgImage: pixels)
    }
}

struct RemoteRunNotice: View {
    let state: RemoteRunState
    let activity: String?

    private var isWorking: Bool { state == .opening || state == .working }

    private var title: String {
        switch state {
        case .opening: "Starting…"
        case .working: "Thinking…"
        case .waitingForInput: "Waiting for input"
        case .blocked: "Run blocked"
        case .failed: "Run failed"
        default: "Run cancelled"
        }
    }

    private var noticeIcon: String {
        switch state {
        case .waitingForInput: "clock"
        case .cancelled: "stop.circle"
        default: "exclamationmark.circle"
        }
    }

    var body: some View {
        HStack(alignment: .center, spacing: 5) {
            if isWorking {
                ProgressView().controlSize(.small).tint(Color.remoteWarmOrange)
            } else {
                Image(systemName: noticeIcon)
            }
            // The desktop's latest activity already contains the useful status while running.
            Text((isWorking || state == .waitingForInput) ? activity ?? title : title)
        }
        .font(.footnote)
        .foregroundStyle(state == .failed ? Color.remoteFailure : .secondary)
        .padding(.horizontal, 10)
        .accessibilityElement(children: .combine)
    }
}
