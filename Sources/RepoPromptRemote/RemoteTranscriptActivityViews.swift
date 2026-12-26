import Foundation
import RepoPromptRemoteProtocol
import SwiftUI

@MainActor
final class RemoteToolDetailCache {
    static let shared = RemoteToolDetailCache()

    private final class PresentationEntry {
        let kind: RemoteToolCardKind
        let detail: RemoteTranscriptDetail
        let summaryOnly: Bool
        let presentation: RemoteToolDetailPresentation?

        init(
            kind: RemoteToolCardKind,
            detail: RemoteTranscriptDetail,
            summaryOnly: Bool,
            presentation: RemoteToolDetailPresentation?
        ) {
            self.kind = kind
            self.detail = detail
            self.summaryOnly = summaryOnly
            self.presentation = presentation
        }
    }

    private final class RecordedDiffEntry {
        let toolName: String?
        let toolStatus: String?
        let summaryOnly: Bool
        let detail: RemoteTranscriptDetail?
        let detailText: String?
        let diff: RemoteRecordedToolDiff?

        init(item: RemoteTranscriptItem, diff: RemoteRecordedToolDiff?) {
            toolName = item.toolName
            toolStatus = item.toolStatus
            summaryOnly = item.summaryOnly
            detail = item.detail
            detailText = item.detailText
            self.diff = diff
        }

        func matches(_ item: RemoteTranscriptItem) -> Bool {
            toolName == item.toolName
                && toolStatus == item.toolStatus
                && summaryOnly == item.summaryOnly
                && detail == item.detail
                && detailText == item.detailText
        }
    }

    private let presentationCache: NSCache<NSString, PresentationEntry> = {
        let cache = NSCache<NSString, PresentationEntry>()
        cache.countLimit = 256
        return cache
    }()

    private let diffCache: NSCache<NSString, RecordedDiffEntry> = {
        let cache = NSCache<NSString, RecordedDiffEntry>()
        cache.countLimit = 256
        return cache
    }()

    private let payloadCache: NSCache<NSString, NSString> = {
        let cache = NSCache<NSString, NSString>()
        cache.countLimit = 256
        cache.totalCostLimit = 4 * 1024 * 1024
        return cache
    }()

    func presentation(
        itemID: UUID,
        kind: RemoteToolCardKind,
        detail: RemoteTranscriptDetail,
        summaryOnly: Bool
    ) -> RemoteToolDetailPresentation? {
        let key = itemID.uuidString as NSString
        if let cached = presentationCache.object(forKey: key),
           cached.kind == kind,
           cached.summaryOnly == summaryOnly,
           cached.detail == detail
        {
            return cached.presentation
        }
        let parsed = RemoteToolDetailPresentation(kind: kind, detail: detail, summaryOnly: summaryOnly)
        presentationCache.setObject(
            PresentationEntry(kind: kind, detail: detail, summaryOnly: summaryOnly, presentation: parsed),
            forKey: key
        )
        return parsed
    }

    func recordedDiff(for item: RemoteTranscriptItem) -> RemoteRecordedToolDiff? {
        let key = item.id.uuidString as NSString
        if let cached = diffCache.object(forKey: key), cached.matches(item) {
            return cached.diff
        }
        let parsed = RemoteRecordedToolDiff(item: item)
        diffCache.setObject(RecordedDiffEntry(item: item, diff: parsed), forKey: key)
        return parsed
    }

    func formattedPayload(_ raw: String) -> String {
        let key = raw as NSString
        if let cached = payloadCache.object(forKey: key) {
            return cached as String
        }
        let formatted = RemoteTranscriptPresentation.formattedToolPayload(raw)
        payloadCache.setObject(formatted as NSString, forKey: key, cost: max(1, formatted.utf8.count))
        return formatted
    }
}

struct RemoteActivityGroupView: View {
    let sessionID: UUID
    let items: [RemoteTranscriptItem]
    let exceptional: Bool
    let isExpanded: Bool
    @Binding var expandedDetailIDs: Set<UUID>
    let onToggleGroup: () -> Void
    let onToggleDetails: (RemoteTranscriptItem) -> Void
    let onLoadDetails: (RemoteTranscriptItem) -> Void

    private var toolNames: [String] {
        Array(Set(items.compactMap(\.toolName))).sorted()
    }

    private var isRecordedQuestion: Bool {
        items.count == 1 && RemoteTranscriptPresentation.isAskUserTool(items.first?.toolName)
    }

    private var diffSummary: RemoteTranscriptDiffSummary? {
        items.count == 1 ? items.first?.diffSummary : nil
    }

    private var accent: Color {
        if isRecordedQuestion, aggregateStatus != .failed { return .remoteWarmOrange }
        return exceptional ? .remoteFailure : .secondary
    }

    private var singleTool: RemoteTranscriptItem? {
        guard items.count == 1, let first = items.first,
              isRecordedQuestion || diffSummary != nil || RemoteToolCardKind(first.toolName) != nil
        else { return nil }
        return first
    }

    private var singleToolKind: RemoteToolCardKind? { RemoteToolCardKind(singleTool?.toolName) }

    private var expanded: Bool {
        singleTool.map { expandedDetailIDs.contains($0.id) } ?? isExpanded
    }

    private var canExpand: Bool {
        singleTool.map(\.canExpandToolDetails) ?? true
    }

    private var aggregateStatus: RemoteToolActivityState? {
        RemoteToolActivityState.aggregate(items)
    }

    private var title: String {
        if isRecordedQuestion { return "Question" }
        if let singleToolKind { return singleToolKind.title }
        if diffSummary != nil { return "Git diff" }
        if exceptional {
            let semantic = items.first.map(RemoteTranscriptPresentation.semanticKind(for:))
            switch semantic {
            case .permission?: return "Permission required"
            case .question?: return "Question"
            case .approval?: return "Approval required"
            default: return "Activity needs attention"
            }
        }
        if items.count == 1, let toolName = items.first?.toolName { return toolName }
        let count = items.filter { $0.toolName != nil }.count
        if count == items.count { return "\(count) tool calls" }
        return "\(items.count) activities"
    }

    private var icon: String {
        if isRecordedQuestion { return "questionmark.circle.fill" }
        if let singleToolKind { return singleToolKind.icon }
        if diffSummary != nil { return "arrow.left.arrow.right" }
        return exceptional ? "exclamationmark.triangle.fill" : "wrench.and.screwdriver"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                if let singleTool { onToggleDetails(singleTool) }
                else { onToggleGroup() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: icon)
                        .font(.caption.weight(.bold))
                        .foregroundStyle(accent)
                        .frame(width: 20, height: 20)
                        .background(accent.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title).font(.footnote.weight(.semibold))
                        if isRecordedQuestion, let singleTool {
                            let preview = RemoteTranscriptPresentation.recordedQuestionPreview(for: singleTool)
                            if let preview {
                                Text(preview).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                            } else if aggregateStatus == .completed {
                                Text("No recorded answer").font(.caption).foregroundStyle(.secondary)
                            }
                        } else if let diffSummary {
                            Text(RemoteTranscriptPresentation.diffSummaryText(diffSummary))
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        } else if let singleTool, let singleToolKind {
                            if let summary = singleToolKind.summary(for: singleTool), !summary.isEmpty {
                                Text(summary).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                            }
                        } else if !toolNames.isEmpty, toolNames != [title] {
                            Text(toolNames.prefix(3).joined(separator: " · "))
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        } else if let text = items.first?.text, !text.isEmpty {
                            Text(text).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        }
                    }
                    Spacer()
                    VStack(alignment: .trailing, spacing: 3) {
                        if let aggregateStatus, !isRecordedQuestion || aggregateStatus == .failed {
                            Text(aggregateStatus.label)
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(aggregateStatus.tint)
                        }
                        if canExpand {
                            Image(systemName: expanded ? "chevron.up" : "chevron.down")
                                .font(.caption.weight(.bold))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .padding(6)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!canExpand)
            .accessibilityValue(canExpand ? (expanded ? "Expanded" : "Collapsed") : "")

            if let singleTool {
                if expanded {
                    RemoteActivityDetailsView(item: singleTool, onLoadDetails: { onLoadDetails(singleTool) })
                        .padding(.horizontal, 10)
                        .padding(.bottom, 6)
                }
                RemoteTranscriptAttachments(sessionID: sessionID, item: singleTool)
            } else if expanded {
                VStack(spacing: 5) {
                    ForEach(items) { item in
                        RemoteActivityItemView(
                            sessionID: sessionID,
                            item: item,
                            isExpanded: expandedDetailIDs.contains(item.id),
                            onToggleDetails: { onToggleDetails(item) },
                            onLoadDetails: { onLoadDetails(item) }
                        )
                    }
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 6)
            }
        }
        .background(accent.opacity(exceptional ? 0.075 : 0.045), in: RoundedRectangle(cornerRadius: 9))
    }
}

private extension RemoteTranscriptItem {
    var canExpandToolDetails: Bool {
        detailAvailable || detail != nil || detailText?.isEmpty == false
    }
}

struct RemoteActivityItemView: View {
    let sessionID: UUID
    let item: RemoteTranscriptItem
    let isExpanded: Bool
    let onToggleDetails: () -> Void
    let onLoadDetails: () -> Void

    private var state: RemoteToolActivityState? { RemoteToolActivityState(item) }
    private var kind: RemoteToolCardKind? { RemoteToolCardKind(item.toolName) }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .top, spacing: 5) {
                if let state {
                    Image(systemName: state.icon)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(state.tint)
                        .accessibilityLabel(state.label)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(kind?.title ?? item.toolName ?? item.role.replacingOccurrences(of: "_", with: " ").capitalized)
                        .font(.caption.weight(.semibold))
                    if let kind, let summary = kind.summary(for: item) {
                        Text(summary).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    } else if kind == nil, let text = item.text, !text.isEmpty {
                        RemoteMarkdownText(markdown: text, textStyle: .caption1, textColor: .secondaryLabel)
                    }
                }
                Spacer()
                if item.canExpandToolDetails {
                    Button(action: onToggleDetails) {
                        Image(systemName: isExpanded ? "eye.slash" : "info.circle")
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(isExpanded ? "Hide tool details" : "Show tool details")
                    .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")
                }
            }
            RemoteTranscriptAttachments(sessionID: sessionID, item: item)
            if isExpanded {
                RemoteActivityDetailsView(item: item, onLoadDetails: onLoadDetails)
            }
        }
        .padding(6)
        .background(Color.secondary.opacity(0.055), in: RoundedRectangle(cornerRadius: 10))
    }
}

struct RemoteActivityDetailsView: View {
    let item: RemoteTranscriptItem
    let onLoadDetails: () -> Void

    var body: some View {
        if let exchange = item.detail?.questionExchange {
            RemoteRecordedQuestionDetails(exchange: exchange).equatable()
        } else if let diff = RemoteToolDetailCache.shared.recordedDiff(for: item) {
            RemoteToolDiffPreviewView(itemID: item.id, preview: diff.preview, detail: item.detail, summary: diff.summary).equatable()
        } else if RemoteTranscriptPresentation.isAskUserTool(item.toolName),
                  RemoteToolActivityState(item) == .completed,
                  item.detail != nil || item.detailText != nil
        {
            Text("Question and answer details are unavailable.")
                .font(.caption)
                .foregroundStyle(.secondary)
        } else if let detail = item.detail {
            RemoteToolDetails(
                itemID: item.id,
                detail: detail,
                kind: RemoteToolCardKind(item.toolName),
                showsSummary: item.text == nil,
                summaryOnly: item.summaryOnly
            )
            .equatable()
        } else if let text = item.detailText, !text.isEmpty {
            RemoteCodeBlock(language: nil, code: text).equatable()
        } else {
            RemoteActivityDetailStatusView(
                itemID: item.id,
                detailAvailable: item.detailAvailable,
                onLoadDetails: onLoadDetails
            )
        }
    }
}

private struct RemoteActivityDetailStatusView: View {
    private struct FetchTrigger: Equatable {
        let itemID: UUID
        let detailAvailable: Bool
        let detailState: RemoteAppModel.TranscriptDetailState?
    }

    @Environment(RemoteTranscriptStore.self) private var transcriptStore
    let itemID: UUID
    let detailAvailable: Bool
    let onLoadDetails: () -> Void

    private var detailState: RemoteAppModel.TranscriptDetailState? {
        transcriptStore.transcriptDetailStates[itemID]
    }

    var body: some View {
        Group {
            if !detailAvailable {
                Text("No additional details")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                switch detailState {
                case .failed?:
                    Button("Retry loading details", action: onLoadDetails)
                        .font(.caption)
                        .frame(minHeight: 44)
                case .loaded?:
                    Text("No additional details")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                case .loading?, nil:
                    ProgressView("Loading details…")
                        .font(.caption)
                }
            }
        }
        .task(id: FetchTrigger(itemID: itemID, detailAvailable: detailAvailable, detailState: detailState)) {
            guard detailAvailable, detailState == nil else { return }
            onLoadDetails()
        }
    }
}

struct RemoteToolDiffPreviewView: View, Equatable {
    let itemID: UUID
    let preview: RemoteTranscriptDiffPreview
    let detail: RemoteTranscriptDetail?
    let summary: RemoteTranscriptDiffSummary?

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if let summary {
                Text(RemoteTranscriptPresentation.diffSummaryText(summary))
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            } else if preview.isTruncated {
                Label("Partial diff preview", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.secondary)
            }
            if !preview.files.contains(where: { $0.patch != nil }) {
                Text("No patch preview available.").foregroundStyle(.secondary)
            }
            ForEach(preview.files.indices, id: \.self) { index in
                let file = preview.files[index]
                if let patch = file.patch {
                    RemoteUnifiedDiff(title: file.path, patch: patch).equatable()
                } else {
                    LabeledContent(file.path) {
                        if let additions = file.additions, let deletions = file.deletions {
                            Text("+\(additions) −\(deletions)").monospacedDigit()
                        }
                    }
                }
            }
            if let detail, detail.resultJSON != nil {
                DisclosureGroup("Raw result") {
                    RemoteToolDetails(
                        itemID: itemID,
                        detail: detail,
                        kind: nil,
                        showsSummary: false,
                        summaryOnly: false
                    )
                    .equatable()
                }
            }
        }
        .font(.caption)
    }
}

struct RemoteRecordedQuestionDetails: View, Equatable {
    let exchange: RemoteRecordedQuestionExchange

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let title = exchange.title {
                Text(title).font(.footnote.weight(.semibold))
            }
            ForEach(exchange.questions.indices, id: \.self) { index in
                let question = exchange.questions[index]
                VStack(alignment: .leading, spacing: 5) {
                    Text(exchange.questions.count == 1 ? "Question" : "Question \(index + 1)")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                    RemoteMarkdownText(markdown: question.prompt, textStyle: .footnote)
                    Text("Answer")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Text(verbatim: answer(for: question))
                        .font(.footnote)
                        .foregroundStyle(question.answer == nil ? .secondary : .primary)
                        .textSelection(.enabled)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func answer(for question: RemoteRecordedQuestionExchange.Question) -> String {
        if question.skipped { return "Skipped" }
        if let answer = question.answer { return answer }
        return exchange.outcome == .timedOut ? "Timed out" : "No answer recorded"
    }
}

private extension RemoteToolActivityState {
    var tint: Color {
        switch self {
        case .running, .warning: .remoteWarmOrange
        case .completed: .remoteSuccess
        case .failed: .remoteFailure
        case .pending, .cancelled, .unknown: .secondary
        }
    }

    var icon: String {
        switch self {
        case .running: "arrow.clockwise"
        case .pending: "clock"
        case .completed: "checkmark.circle"
        case .warning: "exclamationmark.triangle"
        case .failed: "xmark.circle"
        case .cancelled: "stop.circle"
        case .unknown: "questionmark.circle"
        }
    }
}

struct RemoteToolDetails: View, Equatable {
    let itemID: UUID
    let detail: RemoteTranscriptDetail
    let kind: RemoteToolCardKind?
    let showsSummary: Bool
    let summaryOnly: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if showsSummary, let summary = detail.summaryText {
                RemoteMarkdownText(markdown: summary, textStyle: .caption1)
            }
            if let kind,
               let presentation = RemoteToolDetailCache.shared.presentation(
                   itemID: itemID,
                   kind: kind,
                   detail: detail,
                   summaryOnly: summaryOnly
               )
            {
                if !presentation.metadata.isEmpty || presentation.isPartial {
                    let metadata = presentation.metadata + (presentation.isPartial ? ["Partial result"] : [])
                    Text(metadata.joined(separator: " · ")).foregroundStyle(.secondary)
                }
                ForEach(presentation.sections.indices, id: \.self) { index in
                    let section = presentation.sections[index]
                    if section.isDiff {
                        RemoteUnifiedDiff(title: section.title, patch: section.text).equatable()
                    } else {
                        RemoteCodeBlock(language: section.title, code: section.text).equatable()
                    }
                }
                if let exitCode = presentation.exitCode {
                    LabeledContent("Exit code", value: String(exitCode))
                }
            } else {
                payload("Arguments", detail.argumentsJSON)
                payload("Result", detail.resultJSON)
                if !detail.keyPaths.isEmpty {
                    RemoteCodeBlock(language: "Files", code: detail.keyPaths.joined(separator: "\n")).equatable()
                }
                if let exitCode = detail.exitCode { LabeledContent("Exit code", value: String(exitCode)) }
            }
            if let processID = detail.processID { LabeledContent("Process", value: processID) }
            if let thinking = detail.reasoning, !thinking.isEmpty {
                Text("Reasoning").font(.caption.weight(.semibold))
                RemoteMarkdownText(markdown: thinking, textStyle: .caption1)
            }
        }
        .font(.caption)
    }

    @ViewBuilder
    private func payload(_ title: String, _ raw: String?) -> some View {
        if let raw, !raw.isEmpty {
            let value = RemoteToolDetailCache.shared.formattedPayload(raw)
            RemoteCodeBlock(language: title, code: value).equatable()
        }
    }
}
