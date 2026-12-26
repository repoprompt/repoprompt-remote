import RepoPromptRemoteProtocol
@testable import RepoPromptRemote
import XCTest

final class RemoteModelCatalogTests: XCTestCase {
    private let codex = RemoteAgentDescriptor(
        id: "codexExec", displayName: "Codex CLI", isAvailable: true, modelDescriptors: [
            .init(id: "gpt-6.3", displayName: "GPT-6.3 Astra"),
            .init(id: "gpt-6.3-east", displayName: "GPT-6.3 Astra East"),
            .init(id: "gpt-6.2-ultra", displayName: "GPT-6.2 Astra Ultrafast"),
            .init(id: "gpt-6.2-fast", displayName: "GPT-6.2 Astra Fast"),
            .init(id: "gpt-6.2-sol", displayName: "GPT-6.2 Sol"),
            .init(id: "unavailable", displayName: "Unavailable", isAvailable: false),
        ]
    )
    private let other = RemoteAgentDescriptor(
        id: "local", displayName: "Café", isAvailable: true, modelDescriptors: [
            .init(id: "gpt-6.3", displayName: "GPT-6.3 Astra"),
            .init(id: "custom:42", displayName: "日本語モデル")
        ]
    )

    private var catalog: RemoteModelCatalog {
        RemoteModelCatalog(agents: [codex, other]) { _, _ in true }
    }

    func testMobileSearchAcceptsShorthandReorderedTermsAndRawIDs() {
        for query in ["gpt63 east", "  6.3    EAST ", "east ASTRa codex", "codexExec ６３-east", "EAST 63"] {
            XCTAssertEqual(catalog.matches(query: query, providerID: nil).map(\.id.modelID), ["gpt-6.3-east"], query)
        }
        XCTAssertEqual(catalog.matches(query: "62 sol", providerID: nil).map(\.name), ["GPT-6.2 SOL"])
        XCTAssertEqual(catalog.matches(query: "cafe 42", providerID: nil).map(\.name), ["日本語モデル"])
        XCTAssertEqual(catalog.matches(query: "日本語", providerID: nil).map(\.id.modelID), ["custom:42"])
        XCTAssertTrue(catalog.matches(query: "east 62", providerID: nil).isEmpty)
    }

    func testExactNameAndWholeWordOutrankSubstringWithoutReorderingTies() {
        XCTAssertEqual(
            catalog.matches(query: "FAST", providerID: nil).map(\.id.modelID),
            ["gpt-6.2-fast", "gpt-6.2-ultra"]
        )
        XCTAssertEqual(
            catalog.matches(query: "gpt-6.3 astra", providerID: nil).map(\.id.modelID),
            ["gpt-6.3", "gpt-6.3", "gpt-6.3-east"]
        )
        XCTAssertEqual(catalog.matches(query: "   ", providerID: nil).map(\.id), catalog.choices.map(\.id))
    }

    func testScopeAndFavoritesUseBothProviderAndModel() {
        let first = RemoteModelID(agentID: codex.id, modelID: "gpt-6.3")
        let second = RemoteModelID(agentID: other.id, modelID: "gpt-6.3")
        XCTAssertEqual(catalog.matches(query: "63", providerID: other.id).map(\.id), [second])
        XCTAssertEqual(catalog.matches(query: "63", providerID: nil).count, 3)
        XCTAssertTrue(catalog.matches(query: "codex", providerID: other.id).isEmpty)
        let recent = RemoteModelID(agentID: codex.id, modelID: "gpt-6.2-fast")
        XCTAssertEqual(catalog.quickAccess(
            current: first, favorites: [second, first], recent: [second, recent, first, recent]
        ).map(\.id), [first, second, recent])
    }

    func testNoShortcutCanSurfaceDisabledMissingOrForbiddenModels() {
        let unavailable = RemoteAgentDescriptor(
            id: "missing", displayName: "Offline", isAvailable: false, modelDescriptors: codex.modelDescriptors
        )
        let legacy = RemoteAgentDescriptor(id: "legacy", displayName: "Old Mac", models: ["raw"], isAvailable: true)
        let catalog = RemoteModelCatalog(agents: [codex, other, unavailable, legacy]) { model, agent in
            agent != self.other.id && model != "gpt-6.3-east"
        }
        let unavailableID = RemoteModelID(agentID: codex.id, modelID: "unavailable")
        let gone = RemoteModelID(agentID: "missing", modelID: "gpt-6.3")
        let restricted = RemoteModelID(agentID: codex.id, modelID: "gpt-6.3-east")
        let restrictedAgent = RemoteModelID(agentID: other.id, modelID: "gpt-6.3")
        XCTAssertEqual(catalog.providers.map(\.id), [codex.id])
        XCTAssertFalse(catalog.contains(restricted))
        XCTAssertTrue(catalog.matches(query: "east", providerID: nil).isEmpty)
        XCTAssertTrue(catalog.quickAccess(
            current: restricted, favorites: [gone, unavailableID], recent: [restrictedAgent]
        ).isEmpty)
    }

    @MainActor
    func testCachedChoicesFollowChangesInAccessAndProviderAvailability() {
        let cache = RemoteModelCatalog.Cache()
        let unrestricted = RemoteModelAccess(
            currentAgentID: codex.id, controls: nil, supportsStartSelection: true, isEnabled: true
        )
        let disabled = RemoteModelAccess(
            currentAgentID: codex.id, controls: nil, supportsStartSelection: true, isEnabled: false
        )
        let initial = cache.catalog(agents: [codex, other], access: unrestricted)
        XCTAssertEqual(initial.providers.map(\.id), [codex.id, other.id])
        XCTAssertTrue(cache.catalog(agents: [codex, other], access: disabled).choices.isEmpty)
        XCTAssertEqual(cache.catalog(agents: [codex, other], access: unrestricted).choices.map(\.id), initial.choices.map(\.id))
        XCTAssertEqual(cache.catalog(agents: [other], access: unrestricted).providers.map(\.id), [other.id])
    }

    func testLockedProviderAllowsOnlyItsExplicitlyMutableModels() {
        let controls = RemoteSessionConfigurationControls(
            agent: .init(isMutable: false, allowedValueIDs: [codex.id]),
            model: .init(isMutable: true, allowedValueIDs: ["gpt-6.3"]),
            reasoningEffort: .init(isMutable: false)
        )
        let access = RemoteModelAccess(
            currentAgentID: codex.id, controls: controls, supportsStartSelection: false, isEnabled: true
        )
        let catalog = RemoteModelCatalog(agents: [codex, other], canSelect: access.allows)
        XCTAssertEqual(catalog.choices.map(\.id), [RemoteModelID(agentID: codex.id, modelID: "gpt-6.3")])
        let pending = RemoteModelAccess(
            currentAgentID: codex.id, controls: controls, supportsStartSelection: false, isEnabled: false
        )
        XCTAssertFalse(pending.allows("gpt-6.3", for: codex.id))
        let readOnly = RemoteModelAccess(
            currentAgentID: codex.id, controls: nil, supportsStartSelection: false, isEnabled: true
        )
        XCTAssertFalse(readOnly.allows("gpt-6.3", for: codex.id))
        let noAllowedAgents = RemoteModelAccess(
            currentAgentID: codex.id,
            controls: .init(agent: .init(isMutable: false), model: controls.model, reasoningEffort: controls.reasoningEffort),
            supportsStartSelection: false, isEnabled: true
        )
        XCTAssertTrue(noAllowedAgents.allows("gpt-6.3", for: codex.id))
        XCTAssertFalse(noAllowedAgents.allows("gpt-6.3-east", for: codex.id))
        XCTAssertFalse(noAllowedAgents.allows("gpt-6.3", for: other.id))
    }

    func testAgentSwitchHonorsAllowedAgentsAndUsesTheNewProvidersCatalog() {
        let controls = RemoteSessionConfigurationControls(
            agent: .init(isMutable: true, allowedValueIDs: [codex.id, other.id]),
            model: .init(isMutable: true, allowedValueIDs: ["gpt-6.3"]),
            reasoningEffort: .init(isMutable: false)
        )
        let access = RemoteModelAccess(
            currentAgentID: codex.id, controls: controls, supportsStartSelection: false, isEnabled: true
        )
        XCTAssertTrue(access.allows("gpt-6.3", for: codex.id))
        XCTAssertFalse(access.allows("custom:42", for: codex.id))
        XCTAssertTrue(access.allows("custom:42", for: other.id))
        XCTAssertFalse(access.allows("gpt-6.3", for: "removed"))
    }

    func testIdenticalDisplayNamesRemainDistinguishableAndRepeatedIDsAppearOnce() {
        let models = [
            RemoteModelDescriptor(id: "a", displayName: "Local"),
            RemoteModelDescriptor(id: "b", displayName: "Local"),
            RemoteModelDescriptor(id: "a", displayName: "Local"),
        ]
        let agents = ["p1", "p2"].map {
            RemoteAgentDescriptor(id: $0, displayName: "Provider", isAvailable: true, modelDescriptors: models)
        }
        let catalog = RemoteModelCatalog(agents: agents) { _, _ in true }
        XCTAssertEqual(catalog.choices.count, 4)
        XCTAssertEqual(Set(catalog.providers.map(\.name)).count, 2)
        XCTAssertTrue(catalog.choices.allSatisfy(\.showsModelID))
        XCTAssertEqual(Set(catalog.choices.map(\.detail)).count, 4)
    }

    func testRepeatOfSameModelDoesNotExposeAnUnnecessaryID() {
        let model = RemoteModelDescriptor(id: "a", displayName: "Local")
        let agent = RemoteAgentDescriptor(
            id: "local", displayName: "Provider", isAvailable: true, modelDescriptors: [model, model]
        )
        let catalog = RemoteModelCatalog(agents: [agent]) { _, _ in true }
        XCTAssertEqual(catalog.choices.map(\.detail), ["Provider"])
    }

    @MainActor
    func testShortcutsPersistAndClearOnReset() throws {
        let suite = "ModelPickerTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let pinned = RemoteModelID(agentID: codex.id, modelID: "gpt-6.3")
        let shortcuts = RemoteModelShortcuts(defaults: defaults)
        shortcuts.toggleFavorite(pinned)
        let ids = (1...6).map { RemoteModelID(agentID: codex.id, modelID: String($0)) }
        for id in ids { shortcuts.remember(id) }
        shortcuts.remember(ids[4])
        let restored = RemoteModelShortcuts(defaults: defaults)
        XCTAssertEqual(restored.favorites, [pinned])
        XCTAssertEqual(restored.recent, [ids[4], ids[5], ids[3], ids[2]])
        restored.toggleFavorite(pinned)
        XCTAssertTrue(restored.favorites.isEmpty)
        restored.clear()
        XCTAssertTrue(RemoteModelShortcuts(defaults: defaults).recent.isEmpty)
        XCTAssertTrue(RemoteModelShortcuts(defaults: defaults).favorites.isEmpty)
    }
}
