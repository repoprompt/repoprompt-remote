import Foundation
import SwiftUI
import UIKit

enum RemoteMarkdownSection: Equatable {
    case prose([RemoteMarkdownBlock])
    case rich(RemoteMarkdownBlock)
}

struct RemoteUnifiedDiffLine: Equatable {
    enum Kind: Equatable {
        case header
        case hunk
        case addition
        case deletion
        case noNewline
        case context
    }

    let kind: Kind
    let text: String
}

@MainActor
final class RemoteMarkdownCache {
    static let shared = RemoteMarkdownCache()

    private final class SectionsBox {
        let sections: [RemoteMarkdownSection]
        init(_ sections: [RemoteMarkdownSection]) { self.sections = sections }
    }

    private final class DiffLinesBox {
        let lines: [RemoteUnifiedDiffLine]
        init(_ lines: [RemoteUnifiedDiffLine]) { self.lines = lines }
    }

    private let sectionsCache: NSCache<NSString, SectionsBox> = {
        let cache = NSCache<NSString, SectionsBox>()
        cache.countLimit = 256
        cache.totalCostLimit = 2 * 1024 * 1024
        return cache
    }()

    private let attributedCache: NSCache<NSString, NSAttributedString> = {
        let cache = NSCache<NSString, NSAttributedString>()
        cache.countLimit = 512
        cache.totalCostLimit = 8 * 1024 * 1024
        return cache
    }()

    private let diffLinesCache: NSCache<NSString, DiffLinesBox> = {
        let cache = NSCache<NSString, DiffLinesBox>()
        cache.countLimit = 256
        cache.totalCostLimit = 4 * 1024 * 1024
        return cache
    }()

    func sections(for markdown: String) -> [RemoteMarkdownSection] {
        let key = markdown as NSString
        if let cached = sectionsCache.object(forKey: key) {
            return cached.sections
        }
        var result: [RemoteMarkdownSection] = []
        var prose: [RemoteMarkdownBlock] = []
        for block in RemoteMarkdownDocumentParser.parse(markdown) {
            switch block {
            case .paragraph, .heading, .list:
                prose.append(block)
            case .blockQuote, .codeBlock, .table, .image, .thematicBreak:
                if !prose.isEmpty {
                    result.append(.prose(prose))
                    prose.removeAll()
                }
                result.append(.rich(block))
            }
        }
        if !prose.isEmpty { result.append(.prose(prose)) }
        sectionsCache.setObject(SectionsBox(result), forKey: key, cost: max(1, markdown.utf8.count))
        return result
    }

    func proseAttributedString(
        for blocks: [RemoteMarkdownBlock],
        sourceKey: String,
        textStyle: UIFont.TextStyle,
        textColor: UIColor,
        contentSizeCategory: UIContentSizeCategory
    ) -> NSAttributedString {
        let colorKey = Self.colorKey(for: textColor)
        let cacheKey = "prose|\(textStyle.rawValue)|\(contentSizeCategory.rawValue)|\(colorKey)|\(sourceKey)" as NSString
        if let cached = attributedCache.object(forKey: cacheKey) {
            return cached
        }
        let traits = UITraitCollection(preferredContentSizeCategory: contentSizeCategory)
        let font = UIFont.preferredFont(forTextStyle: textStyle, compatibleWith: traits)
        let text = NSMutableAttributedString(string: "")
        for block in blocks {
            if text.length > 0 {
                text.append(NSAttributedString(string: "\n", attributes: [.font: font]))
            }
            switch block {
            case let .paragraph(content):
                appendInline(content, font: font, color: textColor, spacing: 5, to: text)
            case let .heading(level, content):
                let headingStyle: UIFont.TextStyle = switch level {
                case 1: .headline
                case 2: .callout
                default: .subheadline
                }
                let heading = UIFont.preferredFont(forTextStyle: headingStyle, compatibleWith: traits)
                appendInline(
                    content,
                    font: RemoteSelectableText.styled(heading, traits: .traitBold),
                    color: textColor,
                    spacing: 5,
                    headingLevel: level,
                    to: text
                )
            case let .list(items):
                for (index, item) in items.enumerated() {
                    if index > 0 { text.append(NSAttributedString(string: "\n", attributes: [.font: font])) }
                    let marker = switch item.marker {
                    case .bullet: "•"
                    case let .ordered(number): "\(number)."
                    }
                    appendInline(
                        "\(marker)\t\(item.text)",
                        font: font,
                        color: textColor,
                        spacing: index == items.count - 1 ? 5 : 2,
                        listIndent: CGFloat(item.depth) * 16,
                        to: text
                    )
                }
            default:
                break
            }
        }
        let immutable = NSAttributedString(attributedString: text)
        attributedCache.setObject(immutable, forKey: cacheKey, cost: max(1, immutable.length * 2))
        return immutable
    }

    func inlineAttributedString(
        for markdown: String,
        textStyle: UIFont.TextStyle,
        textColor: UIColor,
        bold: Bool,
        contentSizeCategory: UIContentSizeCategory
    ) -> NSAttributedString {
        let colorKey = Self.colorKey(for: textColor)
        let cacheKey = "inline|\(textStyle.rawValue)|\(contentSizeCategory.rawValue)|\(colorKey)|\(bold ? 1 : 0)|\(markdown)" as NSString
        if let cached = attributedCache.object(forKey: cacheKey) {
            return cached
        }
        let traits = UITraitCollection(preferredContentSizeCategory: contentSizeCategory)
        let baseFont = UIFont.preferredFont(forTextStyle: textStyle, compatibleWith: traits)
        let font = bold ? RemoteSelectableText.styled(baseFont, traits: .traitBold) : baseFont
        let rendered = RemoteSelectableText.markdown(markdown, font: font, color: textColor)
        let immutable = NSAttributedString(attributedString: rendered)
        attributedCache.setObject(immutable, forKey: cacheKey, cost: max(1, immutable.length * 2))
        return immutable
    }

    func codeAttributedString(for code: String, fontSize: CGFloat) -> NSAttributedString {
        let sizeKey = Int(round(fontSize * 10))
        let cacheKey = "code|\(sizeKey)|\(code)" as NSString
        if let cached = attributedCache.object(forKey: cacheKey) {
            return cached
        }
        let rendered = NSAttributedString(string: code, attributes: [
            .font: UIFont.monospacedSystemFont(ofSize: fontSize, weight: .regular),
            .foregroundColor: UIColor.label
        ])
        attributedCache.setObject(rendered, forKey: cacheKey, cost: max(1, rendered.length * 2))
        return rendered
    }

    func diffLines(for patch: String) -> [RemoteUnifiedDiffLine] {
        let key = patch as NSString
        if let cached = diffLinesCache.object(forKey: key) {
            return cached.lines
        }
        var lines: [RemoteUnifiedDiffLine] = []
        var isInHunk = false
        for rawLine in patch.components(separatedBy: "\n") {
            if rawLine.hasPrefix("diff --git ") { isInHunk = false }
            let kind: RemoteUnifiedDiffLine.Kind
            if rawLine.hasPrefix("@@") {
                isInHunk = true
                kind = .hunk
            } else if isInHunk, rawLine.hasPrefix("+") {
                kind = .addition
            } else if isInHunk, rawLine.hasPrefix("-") {
                kind = .deletion
            } else if rawLine.hasPrefix("\\ No newline") {
                kind = .noNewline
            } else if !isInHunk {
                kind = .header
            } else {
                kind = .context
            }
            lines.append(RemoteUnifiedDiffLine(kind: kind, text: rawLine))
        }
        diffLinesCache.setObject(DiffLinesBox(lines), forKey: key, cost: max(1, patch.utf8.count))
        return lines
    }

    func diffAttributedString(for patch: String, fontSize: CGFloat) -> NSAttributedString {
        let sizeKey = Int(round(fontSize * 10))
        let cacheKey = "diff|\(sizeKey)|\(patch)" as NSString
        if let cached = attributedCache.object(forKey: cacheKey) {
            return cached
        }
        let parsedLines = diffLines(for: patch)
        let result = NSMutableAttributedString(string: patch, attributes: [
            .font: UIFont.monospacedSystemFont(ofSize: fontSize, weight: .regular),
            .foregroundColor: UIColor.label
        ])
        var location = 0
        for line in parsedLines {
            let length = line.text.utf16.count
            let range = NSRange(location: location, length: length)
            switch line.kind {
            case .hunk:
                result.addAttribute(.foregroundColor, value: UIColor.systemBlue, range: range)
            case .addition:
                result.addAttribute(.backgroundColor, value: UIColor.systemGreen.withAlphaComponent(0.17), range: range)
            case .deletion:
                result.addAttribute(.backgroundColor, value: UIColor.systemRed.withAlphaComponent(0.17), range: range)
            case .header, .noNewline:
                result.addAttribute(.foregroundColor, value: UIColor.secondaryLabel, range: range)
            case .context:
                break
            }
            location += length + 1
        }
        let immutable = NSAttributedString(attributedString: result)
        attributedCache.setObject(immutable, forKey: cacheKey, cost: max(1, immutable.length * 2))
        return immutable
    }

    private func appendInline(
        _ markdown: String,
        font: UIFont,
        color: UIColor,
        spacing: CGFloat,
        listIndent: CGFloat? = nil,
        headingLevel: Int? = nil,
        to text: NSMutableAttributedString
    ) {
        let style = NSMutableParagraphStyle()
        style.paragraphSpacing = spacing
        if let listIndent {
            style.firstLineHeadIndent = listIndent
            style.headIndent = listIndent + 22
            style.tabStops = [NSTextTab(textAlignment: .left, location: style.headIndent)]
        }
        let content = NSMutableAttributedString(
            attributedString: RemoteSelectableText.markdown(markdown, font: font, color: color)
        )
        let range = NSRange(location: 0, length: content.length)
        content.addAttribute(.paragraphStyle, value: style, range: range)
        if let headingLevel {
            content.addAttribute(.accessibilityTextHeadingLevel, value: headingLevel, range: range)
        }
        text.append(content)
    }

    private static func colorKey(for color: UIColor) -> String {
        if color === UIColor.label { return "label" }
        if color === UIColor.secondaryLabel { return "secondary" }
        return color.description
    }
}

struct RemoteMarkdownText: View {
    let markdown: String
    var textStyle: UIFont.TextStyle = .footnote
    var textColor: UIColor = .label
    @Environment(\.dynamicTypeSize) private var typeSize

    private var contentSizeCategory: UIContentSizeCategory {
        UIContentSizeCategory(typeSize)
    }

    var body: some View {
        let sections = RemoteMarkdownCache.shared.sections(for: markdown)
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(sections.enumerated()), id: \.offset) { index, section in
                switch section {
                case let .prose(blocks):
                    let content = RemoteMarkdownCache.shared.proseAttributedString(
                        for: blocks,
                        sourceKey: "\(index):\(markdown)",
                        textStyle: textStyle,
                        textColor: textColor,
                        contentSizeCategory: contentSizeCategory
                    )
                    RemoteSelectableText(content: content)
                case let .rich(block):
                    richBlock(block)
                }
            }
        }
    }

    private func inline(_ text: String, color: UIColor? = nil, bold: Bool = false, wraps: Bool = true) -> RemoteSelectableText {
        let content = RemoteMarkdownCache.shared.inlineAttributedString(
            for: text,
            textStyle: textStyle,
            textColor: color ?? textColor,
            bold: bold,
            contentSizeCategory: contentSizeCategory
        )
        return RemoteSelectableText(content: content, wraps: wraps)
    }

    @ViewBuilder
    private func richBlock(_ block: RemoteMarkdownBlock) -> some View {
        switch block {
        case let .blockQuote(text):
            inline(text, color: .secondaryLabel)
                .padding(.leading, 9)
                .overlay(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 2)
                        .fill(Color.remoteWarmOrange.opacity(0.65))
                        .frame(width: 3)
                        .allowsHitTesting(false)
                }
        case let .codeBlock(language, code):
            if language?.lowercased() == "diff" {
                RemoteUnifiedDiff(title: language, patch: code).equatable()
            } else {
                RemoteCodeBlock(language: language, code: code).equatable()
            }
        case let .table(table):
            ScrollView(.horizontal) {
                Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 4) {
                    GridRow {
                        ForEach(Array(table.header.enumerated()), id: \.offset) { _, cell in
                            inline(cell, bold: true, wraps: false)
                        }
                    }
                    ForEach(Array(table.rows.enumerated()), id: \.offset) { _, row in
                        GridRow {
                            ForEach(Array(row.enumerated()), id: \.offset) { _, cell in
                                inline(cell, wraps: false)
                            }
                        }
                    }
                }
                .fixedSize(horizontal: true, vertical: false)
            }
            .padding(6)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 9))
        case let .image(alt, url):
            RemoteMarkdownImage(alt: alt, url: url)
        case .thematicBreak:
            Divider()
        default:
            EmptyView()
        }
    }
}

struct RemoteCodeBlock: View, Equatable {
    let language: String?
    let code: String
    var isDiff = false
    @State private var copied = false
    @Environment(\.dynamicTypeSize) private var typeSize

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.language == rhs.language && lhs.code == rhs.code && lhs.isDiff == rhs.isDiff
    }

    var body: some View {
        if isDiff {
            RemoteUnifiedDiff(title: language, patch: code).equatable()
        } else {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(language ?? "Code")
                        .font(.caption2.monospaced().weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button {
                        UIPasteboard.general.string = code
                        copied = true
                    } label: {
                        Image(systemName: copied ? "checkmark" : "doc.on.doc")
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(copied ? "Copied" : "Copy code")
                }
                ScrollView(.horizontal) {
                    let traits = UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(typeSize))
                    let size = UIFont.preferredFont(forTextStyle: .footnote, compatibleWith: traits).pointSize
                    RemoteSelectableText(
                        content: RemoteMarkdownCache.shared.codeAttributedString(for: code, fontSize: size),
                        wraps: false
                    )
                }
            }
            .padding(6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 9))
            .onChange(of: code) { _, _ in copied = false }
        }
    }
}

struct RemoteUnifiedDiff: View, Equatable {
    let title: String?
    let patch: String
    @State private var copied = false
    @Environment(\.dynamicTypeSize) private var typeSize

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.title == rhs.title && lhs.patch == rhs.patch
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title ?? "Diff")
                    .font(.caption2.monospaced().weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    UIPasteboard.general.string = patch
                    copied = true
                } label: {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(copied ? "Copied" : "Copy diff preview")
            }
            ScrollView(.horizontal) {
                let traits = UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(typeSize))
                let size = UIFont.preferredFont(forTextStyle: .footnote, compatibleWith: traits).pointSize
                RemoteSelectableText(
                    content: RemoteMarkdownCache.shared.diffAttributedString(for: patch, fontSize: size),
                    wraps: false
                )
            }
        }
        .padding(6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 9))
        .onChange(of: patch) { _, _ in copied = false }
    }
}

struct RemoteMarkdownImage: View {
    let alt: String
    let url: URL
    @State private var loadImage = false

    private var label: String { alt.isEmpty ? "Image" : alt }

    var body: some View {
        if loadImage {
            AsyncImage(url: url) { phase in
                switch phase {
                case let .success(image):
                    image.resizable().scaledToFit()
                        .clipShape(.rect(cornerRadius: remoteTranscriptBubbleRadius))
                        .accessibilityLabel(label)
                case .failure:
                    Label("Image unavailable", systemImage: "photo").accessibilityHint(label)
                default:
                    ProgressView(label)
                }
            }
            .frame(maxHeight: 320)
        } else {
            Button { loadImage = true } label: {
                Label(label, systemImage: "photo")
            }
            .buttonStyle(.bordered)
            .accessibilityHint("Loads the image from its source")
        }
    }
}

/// A read-only text view gives the transcript iOS selection handles and the native editing menu.
struct RemoteSelectableText: UIViewRepresentable {
    let content: NSAttributedString
    var wraps = true

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.backgroundColor = .clear
        view.isEditable = false
        view.isSelectable = true
        view.isScrollEnabled = false
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        view.linkTextAttributes = [.foregroundColor: UIColor.remoteLink, .underlineStyle: NSUnderlineStyle.single.rawValue]
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let paragraphTap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.selectParagraph(_:)))
        paragraphTap.numberOfTapsRequired = 3
        paragraphTap.delegate = context.coordinator
        view.addGestureRecognizer(paragraphTap)
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        guard view.attributedText != content else { return }
        let range = view.selectedRange
        let previous = view.attributedText?.string as NSString?
        let next = content.string as NSString
        view.attributedText = content
        if range.length > 0, let previous, NSMaxRange(range) <= previous.length, NSMaxRange(range) <= next.length,
           previous.substring(with: range) == next.substring(with: range) {
            view.selectedRange = range
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextView, context: Context) -> CGSize? {
        if content.length == 0 { return .zero }
        let widthLimit: CGFloat
        if wraps, let proposedWidth = proposal.width, proposedWidth.isFinite {
            widthLimit = max(1, proposedWidth)
        } else {
            widthLimit = .greatestFiniteMagnitude
        }
        let fitted = uiView.sizeThatFits(CGSize(width: widthLimit, height: .greatestFiniteMagnitude))
        let width = max(1, min(widthLimit, ceil(fitted.width)))
        return CGSize(width: width, height: max(1, ceil(fitted.height)))
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            guard let otherTap = otherGestureRecognizer as? UITapGestureRecognizer else { return false }
            return otherTap.view === gestureRecognizer.view && otherTap.numberOfTapsRequired == 2
        }

        @objc func selectParagraph(_ gesture: UITapGestureRecognizer) {
            guard let view = gesture.view as? UITextView else { return }
            let point = gesture.location(in: view)
            guard let position = view.closestPosition(to: point),
                  let range = RemoteSelectableText.paragraphRange(
                      in: view.text, at: view.offset(from: view.beginningOfDocument, to: position)
                  )
            else { return }

            if !view.isFirstResponder { view.becomeFirstResponder() }
            view.selectedRange = range
            if let menu = view.interactions.first(where: { $0 is UIEditMenuInteraction }) as? UIEditMenuInteraction {
                menu.presentEditMenu(with: UIEditMenuConfiguration(identifier: nil, sourcePoint: point))
            }
        }
    }

    static func paragraphRange(in text: String, at offset: Int) -> NSRange? {
        let text = text as NSString
        guard offset >= 0, offset <= text.length, text.length > 0 else { return nil }
        var start = 0
        var contentEnd = 0
        text.getParagraphStart(&start, end: nil, contentsEnd: &contentEnd, for: NSRange(location: offset, length: 0))
        guard contentEnd > start else { return nil }
        return NSRange(location: start, length: contentEnd - start)
    }

    static func markdown(_ markdown: String, font: UIFont, color: UIColor) -> NSAttributedString {
        let attributed = (try? AttributedString(markdown: markdown, options: .init(
            interpretedSyntax: .inlineOnlyPreservingWhitespace
        ))) ?? AttributedString(markdown)
        let result = NSMutableAttributedString(string: "")
        for run in attributed.runs {
            let intent = run.inlinePresentationIntent ?? []
            var traits: UIFontDescriptor.SymbolicTraits = []
            if intent.contains(.stronglyEmphasized) { traits.insert(.traitBold) }
            if intent.contains(.emphasized) { traits.insert(.traitItalic) }
            let base = intent.contains(.code) ? UIFont.monospacedSystemFont(ofSize: font.pointSize, weight: .regular) : font
            var attributes: [NSAttributedString.Key: Any] = [.font: styled(base, traits: traits), .foregroundColor: color]
            if intent.contains(.strikethrough) { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            if let link = run.link { attributes[.link] = link }
            result.append(NSAttributedString(string: String(attributed[run.range].characters), attributes: attributes))
        }
        return result
    }

    static func styled(_ font: UIFont, traits: UIFontDescriptor.SymbolicTraits) -> UIFont {
        let combined = font.fontDescriptor.symbolicTraits.union(traits)
        guard !traits.isEmpty, let descriptor = font.fontDescriptor.withSymbolicTraits(combined) else { return font }
        return UIFont(descriptor: descriptor, size: font.pointSize)
    }
}
