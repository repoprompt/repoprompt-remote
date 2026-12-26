import CoreGraphics
import Foundation
import RepoPromptRemoteProtocol
import XCTest
@testable import RepoPromptRemote

final class RemoteTranscriptPresentationTests: XCTestCase {
    func testLegacySemanticFallbackPreservesAssistantNarrative() {
        XCTAssertEqual(
            RemoteTranscriptPresentation.semanticKind(for: item(kind: .request, role: "user")),
            .userRequest
        )
        XCTAssertEqual(
            RemoteTranscriptPresentation.semanticKind(for: item(kind: .activity, role: "assistant")),
            .assistantPreamble
        )
        XCTAssertEqual(
            RemoteTranscriptPresentation.semanticKind(for: item(kind: .conclusion, role: "assistant")),
            .assistantAnswer
        )
        XCTAssertEqual(
            RemoteTranscriptPresentation.semanticKind(for: item(kind: .activity, role: "assistant", tool: "read_file")),
            .compactActivity
        )
    }

    func testReadAndSearchResultsShowContentsAndRanges() throws {
        let read = try XCTUnwrap(RemoteToolDetailPresentation(
            kind: .read,
            detail: .init(resultJSON: #"{"structuredContent":{"display_path":"Sources/A.swift","first_line":4,"last_line":6,"content":"let value = 4"}}"#),
            summaryOnly: false
        ))
        XCTAssertEqual(read.metadata, ["Lines 4–6"])
        XCTAssertEqual(read.sections.map(\.text), ["Sources/A.swift", "let value = 4"])
        let search = try XCTUnwrap(RemoteToolDetailPresentation(
            kind: .search,
            detail: .init(
                argumentsJSON: #"{"pattern":"value"}"#,
                resultJSON: #"{"total_matches":1,"size_limit_hit":true,"content_match_groups":[{"path":"Sources/A.swift","lines":[{"line_number":4,"line_text":"let value = 4"}]}]}"#
            ),
            summaryOnly: false
        ))
        XCTAssertEqual(search.metadata, ["1 match"])
        XCTAssertEqual(search.sections.map(\.text), ["value", "Sources/A.swift:4: let value = 4"])
        XCTAssertTrue(search.isPartial)
    }

    func testShellResultShowsCommandOutputAndExitCode() throws {
        XCTAssertEqual(RemoteToolCardKind("functions.exec_command"), .shell)
        let shell = try XCTUnwrap(RemoteToolDetailPresentation(
            kind: .shell,
            detail: .init(resultJSON: #"{"command":"swift build","status":"failed","aggregatedOutput":"Build failed","exitCode":1}"#),
            summaryOnly: false
        ))
        XCTAssertEqual(shell.sections.map(\.text), ["swift build", "Build failed"])
        XCTAssertEqual(shell.exitCode, 1)
    }

    func testEditResultShowsPerFileDiffAndFallsBackOnTruncatedJSON() throws {
        let patch = try XCTUnwrap(RemoteToolDetailPresentation(
            kind: .edit,
            detail: .init(resultJSON: #"{"changes":[{"path":"Sources/A.swift","diff":"--- a/A.swift\n+++ b/A.swift\n@@ -1 +1 @@\n-old\n+new"}]}"#),
            summaryOnly: false
        ))
        XCTAssertEqual(patch.metadata, ["+1 −1 lines"])
        XCTAssertEqual(patch.sections.first?.title, "Sources/A.swift")
        XCTAssertEqual(patch.sections.first?.isDiff, true)
        XCTAssertNil(RemoteToolDetailPresentation(
            kind: .edit, detail: .init(resultJSON: #"{"changes":["#), summaryOnly: true
        ))
        XCTAssertNil(RemoteToolCardKind("unknown_external_tool"))
    }

    func testOrdinaryActivityGroupsBetweenNarrativeRows() {
        let request = item(kind: .request, role: "user", semantic: .userRequest)
        let firstTool = item(kind: .activity, role: "tool", semantic: .compactActivity, tool: "read_file")
        let secondTool = item(kind: .activity, role: "tool", semantic: .compactActivity, tool: "file_search")
        let answer = item(kind: .conclusion, role: "assistant", semantic: .assistantAnswer)

        let elements = RemoteTranscriptPresentation.elements(from: [request, firstTool, secondTool, answer])
        XCTAssertEqual(elements.count, 3)
        guard case let .activityGroup(items, exceptional) = elements[1] else {
            return XCTFail("Expected an activity group")
        }
        XCTAssertEqual(items.map(\.id), [firstTool.id, secondTool.id])
        XCTAssertFalse(exceptional)
    }

    func testExceptionalActivityIsSeparatedAndExposed() {
        let successful = item(
            kind: .activity,
            role: "tool",
            semantic: .compactActivity,
            tool: "read_file",
            status: "completed"
        )
        let failed = item(
            kind: .activity,
            role: "tool",
            semantic: .compactActivity,
            tool: "apply_edits",
            status: "failed"
        )

        let elements = RemoteTranscriptPresentation.elements(from: [successful, failed])
        XCTAssertEqual(elements.count, 2)
        guard case let .activityGroup(items, exceptional) = elements[1] else {
            return XCTFail("Expected exceptional activity")
        }
        XCTAssertEqual(items, [failed])
        XCTAssertTrue(exceptional)
    }

    func testExplicitQuestionAndApprovalAreNeverCollapsedIntoOrdinaryTools() {
        let question = item(kind: .activity, role: "system", semantic: .question)
        let approval = item(kind: .activity, role: "system", semantic: .approval)
        let elements = RemoteTranscriptPresentation.elements(from: [question, approval])

        XCTAssertEqual(elements.count, 2)
        for element in elements {
            guard case let .activityGroup(_, exceptional) = element else {
                return XCTFail("Expected exceptional interaction activity")
            }
            XCTAssertTrue(exceptional)
        }
    }

    func testRecordedQuestionPreviewShowsChoicesAndSuppressesToolStatusSummary() {
        let recorded = item(kind: .activity, role: "tool", tool: "mcp__RepoPrompt__ask_user",
                            status: "success", text: "Color: Blue · Shape: Square")
        let old = item(kind: .activity, role: "tool", tool: "ask_user", status: "success",
                       text: "ask_user • success")
        XCTAssertEqual(RemoteTranscriptPresentation.semanticKind(for: recorded), .question)
        XCTAssertEqual(RemoteTranscriptPresentation.recordedQuestionPreview(for: recorded), "Color: Blue · Shape: Square")
        XCTAssertNil(RemoteTranscriptPresentation.recordedQuestionPreview(for: old))
    }

    func testRecordedQuestionsRenderAsCardsEvenWithAssistantClassification() {
        let recorded = item(kind: .conclusion, role: "assistant", semantic: .assistantAnswer,
                            tool: "mcp__RepoPrompt__ask_user", status: "success", text: "Blue")
        let preamble = item(kind: .activity, role: "assistant", semantic: .assistantPreamble,
                            tool: "ask_user", status: "success", text: "Q1: Pill · Q2: Sidebar")
        let reply = item(kind: .conclusion, role: "assistant", semantic: .assistantAnswer,
                         text: "Both answers came through.")

        XCTAssertEqual(RemoteTranscriptPresentation.elements(from: [recorded, preamble, reply]), [
            .activityGroup([recorded], exceptional: true),
            .activityGroup([preamble], exceptional: true),
            .narrative(reply, .assistantAnswer)
        ])
    }

    func testTypedDiffSummaryIsVisibleInItsOwnCardBeforeDetailsLoad() {
        let summary = RemoteTranscriptDiffSummary(fileCount: 2, additions: 15, deletions: 3)
        let diff = item(kind: .activity, role: "tool", semantic: .compactActivity, tool: "git",
                        status: "success", diffSummary: summary)
        let read = item(kind: .activity, role: "tool", tool: "read_file", status: "success")

        XCTAssertEqual(RemoteTranscriptPresentation.diffSummaryText(summary), "2 files  +15 −3")
        XCTAssertEqual(RemoteTranscriptPresentation.elements(from: [diff, read]), [
            .activityGroup([diff], exceptional: false),
            .activityGroup([read], exceptional: false)
        ])
        XCTAssertNil(diff.detail)
    }

    func testLegacyGitDiffPreservesRecordedTotalsAndHunks() throws {
        let result = #"{"op":"diff","diff":{"totals":{"files":1,"insertions":20,"deletions":8},"files":[{"path":"docs/My File.md","insertions":20,"deletions":8,"hunks":[{"header":"@@ -1 +1 @@","patch":"-old\n+new"}]}],"truncated":true}}"#
        let diff = try XCTUnwrap(recordedDiff(tool: "mcp__RepoPromptCE__git", result: result))
        XCTAssertEqual(diff.summary.map(RemoteTranscriptPresentation.diffSummaryText), "docs/My File.md  +20 −8 · Partial")
        XCTAssertEqual(diff.preview, .init(files: [
            .init(path: "docs/My File.md", additions: 20, deletions: 8, patch: "@@ -1 +1 @@\n-old\n+new")
        ], isTruncated: true))
    }

    func testLegacyApplyEditsCountsChangedLinesThatLookLikeFileHeaders() throws {
        let result = #"{"unified_diff":"--- a//workspace/README.md\n+++ b//workspace/README.md\n@@ -1 +1,2 @@\n--- erased\n+++ inserted\n+new line\n\\ No newline at end of file"}"#
        let diff = try XCTUnwrap(recordedDiff(tool: "apply_edits", result: result))
        XCTAssertEqual(diff.summary.map(RemoteTranscriptPresentation.diffSummaryText), "README.md  +2 −1")
    }

    func testLegacyGitMarkdownKeepsFencedFilePatchesSeparate() throws {
        let result = #"""
        {"content":[{"type":"text","text":"## Git Diff\n### Patches\n#### `a.md`\n```diff\n--- a/a.md\n+++ b/a.md\n@@ -1 +1 @@\n-old\n+new\n```\n#### `b.md`\n```diff\n@@ -1 +1,2 @@\n same\n+new\n```"}]}
        """#
        let diff = try XCTUnwrap(recordedDiff(tool: "git", result: result))
        XCTAssertEqual(diff.summary.map(RemoteTranscriptPresentation.diffSummaryText), "2 files  +2 −1")
        XCTAssertEqual(diff.preview.files.map(\.path), ["a.md", "b.md"])
    }

    func testLegacyGitDiffPreservesSummaryOnlyResultsAndSkipsOtherOperations() throws {
        let summary = #"{"op":"diff","diff":{"totals":{"files":3,"insertions":9,"deletions":2}}}"#
        let diff = try XCTUnwrap(recordedDiff(tool: "git", result: summary))
        XCTAssertEqual(diff.summary.map(RemoteTranscriptPresentation.diffSummaryText), "3 files  +9 −2")
        XCTAssertTrue(diff.preview.files.isEmpty)
        XCTAssertNil(recordedDiff(tool: "git", result: #"{"op":"status"}"#))
        XCTAssertNil(recordedDiff(tool: "apply_edits", result: #"{"edits_applied":1}"#))
    }

    private func recordedDiff(tool: String, result: String) -> RemoteRecordedToolDiff? {
        RemoteRecordedToolDiff(item: item(kind: .activity, role: "tool", tool: tool, detail: .init(resultJSON: result)))
    }

    func testMarkdownParserSeparatesHeadingsParagraphsAndLists() {
        let markdown = """
        # Status

        First **paragraph**.

        Second paragraph
        continues.

        1. First
        2. Second
          - Nested
        """

        XCTAssertEqual(RemoteMarkdownDocumentParser.parse(markdown), [
            .heading(level: 1, text: "Status"),
            .paragraph("First **paragraph**."),
            .paragraph("Second paragraph continues."),
            .list([
                RemoteMarkdownListItem(marker: .ordered(1), depth: 0, text: "First"),
                RemoteMarkdownListItem(marker: .ordered(2), depth: 0, text: "Second"),
                RemoteMarkdownListItem(marker: .bullet, depth: 1, text: "Nested")
            ])
        ])
    }

    func testMarkdownParserPreservesHardBreaksAndBlockContent() {
        let markdown = """
        Alternate heading
        -----------------

        First line\\
        second line\\
        third line

        > Quoted **text**
        > continues

        ```swift
        let value = 42
        print(value)
        ```

        ---
        """

        XCTAssertEqual(RemoteMarkdownDocumentParser.parse(markdown), [
            .heading(level: 2, text: "Alternate heading"),
            .paragraph("First line\nsecond line\nthird line"),
            .blockQuote("Quoted **text** continues"),
            .codeBlock(language: "swift", code: "let value = 42\nprint(value)"),
            .thematicBreak
        ])
    }

    func testMarkdownParserKeepsIndentedAndNestedCodeAsBlocks() {
        let markdown = """
            # literal heading
            - literal list

        - Run this:
          ```sh
          make test
          ```
        """

        XCTAssertEqual(RemoteMarkdownDocumentParser.parse(markdown), [
            .codeBlock(language: nil, code: "# literal heading\n- literal list"),
            .list([
                RemoteMarkdownListItem(marker: .bullet, depth: 0, text: "Run this:")
            ]),
            .codeBlock(language: "sh", code: "make test")
        ])
    }

    func testMarkdownParserDistinguishesSpacedDividerAndPreservesTables() {
        let markdown = """
        Paragraph
        - - -

        | Name | Result |
        | :--- | ---: |
        | Build | **Passed** |
        | Tests |
        """

        XCTAssertEqual(RemoteMarkdownDocumentParser.parse(markdown), [
            .paragraph("Paragraph"),
            .thematicBreak,
            .table(RemoteMarkdownTable(
                header: ["Name", "Result"],
                rows: [
                    ["Build", "**Passed**"],
                    ["Tests"]
                ]
            ))
        ])
    }

    func testMarkdownParserHandlesEmptyAndUnmatchedFenceInput() {
        XCTAssertEqual(RemoteMarkdownDocumentParser.parse(""), [])
        XCTAssertEqual(RemoteMarkdownDocumentParser.parse("```\nunfinished"), [
            .codeBlock(language: nil, code: "unfinished")
        ])
    }

    func testMarkdownParserTreatsSingleLineInlineTripleBackticksAsParagraphNotUnclosedFence() {
        let markdown = """
        ```foo```

        Following paragraph stays normal.
        """

        XCTAssertEqual(RemoteMarkdownDocumentParser.parse(markdown), [
            .paragraph("```foo```"),
            .paragraph("Following paragraph stays normal.")
        ])

        let inlineWithTrailingText = """
        ```inline code``` followed by text
        More text in the same paragraph.
        """
        XCTAssertEqual(RemoteMarkdownDocumentParser.parse(inlineWithTrailingText), [
            .paragraph("```inline code``` followed by text More text in the same paragraph.")
        ])
    }

    func testMarkdownParserParsesFourSpaceNestedListItemsAsListNotCodeBlock() {
        let contiguous = """
        - Parent
            - Nested bullet
            1. Nested ordered
        """
        XCTAssertEqual(RemoteMarkdownDocumentParser.parse(contiguous), [
            .list([
                RemoteMarkdownListItem(marker: .bullet, depth: 0, text: "Parent"),
                RemoteMarkdownListItem(marker: .bullet, depth: 2, text: "Nested bullet"),
                RemoteMarkdownListItem(marker: .ordered(1), depth: 2, text: "Nested ordered")
            ])
        ])

        let looseNested = """
        1. First

            - Nested after blank line
            2. Ordered nested after blank line
        """
        XCTAssertEqual(RemoteMarkdownDocumentParser.parse(looseNested), [
            .list([
                RemoteMarkdownListItem(marker: .ordered(1), depth: 0, text: "First"),
                RemoteMarkdownListItem(marker: .bullet, depth: 2, text: "Nested after blank line"),
                RemoteMarkdownListItem(marker: .ordered(2), depth: 2, text: "Ordered nested after blank line")
            ])
        ])

        let afterContinuation = """
        - Parent item
          Continuation line
            - Nested after continuation
        """
        XCTAssertEqual(RemoteMarkdownDocumentParser.parse(afterContinuation), [
            .list([
                RemoteMarkdownListItem(marker: .bullet, depth: 0, text: "Parent item")
            ]),
            .paragraph("Continuation line"),
            .list([
                RemoteMarkdownListItem(marker: .bullet, depth: 2, text: "Nested after continuation")
            ])
        ])
    }

    func testTranscriptPhotoSizingSafelyHandlesZeroAndInvalidDimensions() {
        let bounds = CGSize(width: 240, height: 220)

        for invalid in [
            CGSize.zero,
            CGSize(width: 0, height: 100),
            CGSize(width: 100, height: 0),
            CGSize(width: -50, height: 100),
            CGSize(width: CGFloat.nan, height: 100),
            CGSize(width: 100, height: CGFloat.infinity)
        ] {
            let fitted = RemoteTranscriptPhotoLayout.fittedSize(for: invalid, maxBounds: bounds)
            XCTAssertTrue(fitted.width.isFinite && fitted.width > 0, "Expected valid width for \(invalid), got \(fitted)")
            XCTAssertTrue(fitted.height.isFinite && fitted.height > 0, "Expected valid height for \(invalid), got \(fitted)")
            XCTAssertLessThanOrEqual(fitted.width, bounds.width)
            XCTAssertLessThanOrEqual(fitted.height, bounds.height)
        }

        let landscape = RemoteTranscriptPhotoLayout.fittedSize(for: CGSize(width: 800, height: 400), maxBounds: bounds)
        XCTAssertEqual(landscape.width, 240, accuracy: 0.01)
        XCTAssertEqual(landscape.height, 120, accuracy: 0.01)

        let portrait = RemoteTranscriptPhotoLayout.fittedSize(for: CGSize(width: 400, height: 800), maxBounds: bounds)
        XCTAssertEqual(portrait.width, 110, accuracy: 0.01)
        XCTAssertEqual(portrait.height, 220, accuracy: 0.01)
    }

    func testAttachmentNamingGeneratesUniquePhotoFilenames() {
        let uuidURL = URL(fileURLWithPath: "/tmp/\(UUID().uuidString).jpeg")
        let initialGeneric = RemoteAttachmentNaming.initialPhotoName(for: uuidURL)
        XCTAssertEqual(initialGeneric, "Photo.jpeg")

        var existing: Set<String> = []
        let first = RemoteAttachmentNaming.uniquePhotoFileName(for: initialGeneric, existingNames: existing)
        XCTAssertEqual(first, "Photo-1.jpeg")
        existing.insert(first)

        let second = RemoteAttachmentNaming.uniquePhotoFileName(for: initialGeneric, existingNames: existing)
        XCTAssertEqual(second, "Photo-2.jpeg")
        existing.insert(second)

        let originalURL = URL(fileURLWithPath: "/tmp/IMG_4210.heic")
        let initialOriginal = RemoteAttachmentNaming.initialPhotoName(for: originalURL)
        XCTAssertEqual(initialOriginal, "IMG_4210.heic")

        let preserved = RemoteAttachmentNaming.uniquePhotoFileName(for: initialOriginal, existingNames: existing)
        XCTAssertEqual(preserved, "IMG_4210.heic")
        existing.insert(preserved)

        let disambiguated = RemoteAttachmentNaming.uniquePhotoFileName(for: initialOriginal, existingNames: existing)
        XCTAssertEqual(disambiguated, "IMG_4210-2.heic")
    }

    func testAttachmentDeduplicatorDetectsIdenticalFilesAndPhotos() {
        let first = RemoteDraftAttachment(name: "notes.txt", bytes: Data("hello".utf8), thumbnail: nil)
        let exactCopy = RemoteDraftAttachment(name: "notes.txt", bytes: Data("hello".utf8), thumbnail: nil)
        let differentContentSameName = RemoteDraftAttachment(name: "notes.txt", bytes: Data("world".utf8), thumbnail: nil)
        let sameContentDifferentName = RemoteDraftAttachment(name: "Photo-2.jpeg", bytes: Data("hello".utf8), thumbnail: nil)

        XCTAssertTrue(RemoteAttachmentDeduplicator.isDuplicate(exactCopy, in: [first], requireMatchingName: true))
        XCTAssertFalse(RemoteAttachmentDeduplicator.isDuplicate(differentContentSameName, in: [first], requireMatchingName: true))
        XCTAssertFalse(RemoteAttachmentDeduplicator.isDuplicate(sameContentDifferentName, in: [first], requireMatchingName: true))
        XCTAssertTrue(RemoteAttachmentDeduplicator.isDuplicate(sameContentDifferentName, in: [first], requireMatchingName: false))

        let uniqueFiles = RemoteAttachmentDeduplicator.deduplicating(
            [first, exactCopy, differentContentSameName],
            requireMatchingName: true
        )
        XCTAssertEqual(uniqueFiles.map(\.id), [first.id, differentContentSameName.id])
    }

    func testToolStateDistinguishesPendingRunningCompletedAndUnknown() {
        let queued = item(kind: .activity, role: "tool", tool: "exec", status: "pending")
        let running = item(kind: .activity, role: "tool", tool: "exec", status: "running")
        let complete = item(kind: .activity, role: "tool", tool: "exec", status: "success")
        let unknown = item(kind: .activity, role: "tool", tool: "exec", status: "unknown")
        let cancelled = item(kind: .activity, role: "tool", tool: "exec", status: "cancelled")
        XCTAssertEqual(RemoteToolActivityState(queued), .pending)
        XCTAssertEqual(RemoteToolActivityState(unknown), .unknown)
        XCTAssertEqual(RemoteToolActivityState(cancelled), .cancelled)
        XCTAssertEqual(RemoteToolActivityState.aggregate([complete, running, queued]), .running)
        XCTAssertEqual(RemoteToolActivityState.aggregate([complete]), .completed)
    }

    func testMarkdownImageRequiresHTTPSAndPreservesItsPosition() throws {
        let url = try XCTUnwrap(URL(string: "https://example.test/preview.png"))
        XCTAssertEqual(RemoteMarkdownDocumentParser.parse("""
        Above
        ![Build output](https://example.test/preview.png)
        Below
        """), [.paragraph("Above"), .image(alt: "Build output", url: url), .paragraph("Below")])
        let local = "![Local](file:///tmp/image.png)"
        XCTAssertEqual(RemoteMarkdownDocumentParser.parse(local), [.paragraph(local)])
    }

    private func item(
        kind: RemoteTranscriptItemKind,
        role: String,
        semantic: RemoteTranscriptSemanticKind? = nil,
        tool: String? = nil,
        status: String? = nil,
        text: String = "Visible text",
        diffSummary: RemoteTranscriptDiffSummary? = nil,
        detail: RemoteTranscriptDetail? = nil
    ) -> RemoteTranscriptItem {
        RemoteTranscriptItem(
            id: UUID(),
            turnID: UUID(),
            timestamp: Date(),
            sequenceIndex: 0,
            kind: kind,
            semanticKind: semantic,
            role: role,
            text: text,
            toolName: tool,
            toolStatus: status,
            detailAvailable: tool != nil,
            detail: detail,
            diffSummary: diffSummary
        )
    }
}

final class RemoteCommandActivityStateTests: XCTestCase {
    func testOverlappingCommandsRemainIndependent() {
        let firstID = UUID()
        let secondID = UUID()
        var state = RemoteCommandActivityState()

        state.begin(firstID)
        state.begin(secondID)
        state.end(firstID)
        state.record(RemoteCommandCompletion(
            commandID: firstID,
            operation: .respond,
            outcome: .failed
        ))

        XCTAssertFalse(state.inFlightIDs.contains(firstID))
        XCTAssertTrue(state.inFlightIDs.contains(secondID))
        XCTAssertEqual(state.completion(for: firstID)?.outcome, .failed)
        XCTAssertNil(state.completion(for: secondID))
    }
}

final class RemotePendingSessionRouteResolverTests: XCTestCase {
    func testPendingRouteBecomesResolvableFromLaterHistory() {
        let sessionID = UUID()
        XCTAssertNil(RemotePendingSessionRouteResolver.workspaceID(
            for: sessionID,
            provisionalRoutes: [],
            sessions: [],
            historyEntries: []
        ))

        let history = RemoteHistoryEntry(
            id: sessionID,
            workspaceID: "workspace-history",
            sessionName: "Saved chat",
            lastActivityAt: Date()
        )
        XCTAssertEqual(
            RemotePendingSessionRouteResolver.workspaceID(
                for: sessionID,
                provisionalRoutes: [],
                sessions: [],
                historyEntries: [history]
            ),
            "workspace-history"
        )
    }

    func testAcceptedProvisionalRouteWinsUntilAuthoritativeStateArrives() {
        let sessionID = UUID()
        let provisional = RemoteProvisionalSessionRoute(
            sessionID: sessionID,
            workspaceID: "workspace-provisional",
            title: "New chat",
            runState: .opening,
            createdAt: Date()
        )
        let history = RemoteHistoryEntry(
            id: sessionID,
            workspaceID: "workspace-history",
            sessionName: "Persisted later",
            lastActivityAt: Date()
        )
        XCTAssertEqual(
            RemotePendingSessionRouteResolver.workspaceID(
                for: sessionID,
                provisionalRoutes: [provisional],
                sessions: [],
                historyEntries: [history]
            ),
            "workspace-provisional"
        )
    }
}
