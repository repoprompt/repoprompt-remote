import Foundation
import RepoPromptRemoteProtocol
@testable import RepoPromptRemote
import XCTest

final class WorkspaceVoiceAudioPolicyTests: XCTestCase {
    func testOnlyCompleteExplicitCommandsMatch() {
        XCTAssertTrue(WorkspaceVoiceHandoff.isCommand("Go work on that, and let me know."))
        for text in ["Don't go work on that and let me know", "\"Go work on that and let me know\"",
                     "Go work on that and let me know?", "If I say go work on that and let me know", "Let me know"] {
            XCTAssertFalse(WorkspaceVoiceHandoff.isCommand(text), text)
        }
    }

    func testAutomaticPauseRequiresTheCurrentTurnAndDrainedSuccessfulAudio() {
        var handoff = WorkspaceVoiceHandoff()
        let now = ContinuousClock.now
        let events: [(String, WorkspaceVoiceHandoff.Action)] = [
            (#"{"type":"input_audio_buffer.speech_started"}"#, .cancelTail),
            (#"{"type":"input_audio_buffer.speech_stopped","item_id":"user"}"#, .none),
            (#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"user","transcript":"Go work on that and let me know."}"#, .none),
            (#"{"type":"output_audio_buffer.started","response_id":"reply"}"#, .cancelTail),
            (#"{"type":"response.done","response":{"id":"reply","status":"completed"}}"#, .none),
            (#"{"type":"output_audio_buffer.stopped","response_id":"old-reply"}"#, .none),
            (#"{"type":"output_audio_buffer.stopped","response_id":"reply"}"#, .pauseAfterTail),
            (#"{"type":"output_audio_buffer.stopped","response_id":"reply"}"#, .none),
        ]
        for (event, expected) in events {
            XCTAssertEqual(handoff.receive(Data(event.utf8), now: now), expected, event)
        }
    }

    func testCancellationBargeInAndExpiryCannotPauseLaterTurn() {
        let now = ContinuousClock.now
        let start = [
            #"{"type":"input_audio_buffer.speech_started"}"#,
            #"{"type":"input_audio_buffer.speech_stopped","item_id":"user"}"#,
            #"{"type":"conversation.item.input_audio_transcription.completed","item_id":"user","transcript":"Go work on that and let me know."}"#,
            #"{"type":"output_audio_buffer.started","response_id":"reply"}"#,
        ]
        for (cancel, delay) in [
            (#"{"type":"response.done","response":{"id":"reply","status":"cancelled"}}"#, Duration.zero),
            (#"{"type":"input_audio_buffer.speech_started"}"#, .zero),
            (#"{"type":"output_audio_buffer.cleared"}"#, .zero),
            (#"{"type":"unknown"}"#, .seconds(21)),
        ] {
            var handoff = WorkspaceVoiceHandoff()
            for event in start + [cancel] { _ = handoff.receive(Data(event.utf8), now: now) }
            for event in [
                #"{"type":"response.done","response":{"id":"reply","status":"completed"}}"#,
                #"{"type":"output_audio_buffer.stopped","response_id":"reply"}"#,
            ] {
                XCTAssertEqual(handoff.receive(Data(event.utf8), now: now + delay), .none, cancel)
            }
        }
    }

    func testUpdateBaselineAndDeduplicationAreScopedToExactChat() {
        let chat = UUID(), unrelated = UUID()
        var updates = WorkspaceVoiceUpdates()
        func snapshot(_ state: RemoteRunState, id: UUID = chat, interaction: String? = nil,
                      kind: RemoteInteractionKind? = nil) -> WorkspaceVoiceUpdates.Observation {
            .init(chatID: id, state: state, interactionID: interaction, interactionKind: kind)
        }
        XCTAssertNil(updates.observe(snapshot(.completed)))
        XCTAssertNil(updates.observe(snapshot(.working)))
        let question = snapshot(.waitingForInput, interaction: "request-a", kind: .question)
        XCTAssertEqual(updates.observe(question), .input)
        XCTAssertNil(updates.observe(question))
        XCTAssertEqual(updates.observe(snapshot(.waitingForInput, interaction: "request-b", kind: .secretInput)), .review)
        XCTAssertEqual(updates.observe(snapshot(.completed)), .completed)
        XCTAssertNil(updates.observe(snapshot(.working)))
        XCTAssertNil(updates.observe(snapshot(.failed, id: unrelated)))
        XCTAssertNil(updates.observe(nil))
        XCTAssertNil(updates.observe(snapshot(.failed)))
        XCTAssertNil(updates.observe(snapshot(.working)))
        XCTAssertEqual(updates.observe(snapshot(.failed)), .failed)
    }
}
