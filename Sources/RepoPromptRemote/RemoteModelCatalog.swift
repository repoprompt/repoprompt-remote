import Foundation
import Observation
import RepoPromptRemoteProtocol

/// The same model slug can be offered by different providers or accounts.
struct RemoteModelID: Hashable, Codable {
    let agentID: String
    let modelID: String

    init(agentID: String, modelID: String) {
        self.agentID = agentID
        self.modelID = modelID
    }

    init?(_ agentID: String?, _ modelID: String?) {
        guard let agentID, let modelID else { return nil }
        self.init(agentID: agentID, modelID: modelID)
    }
}

/// A locked provider can still offer a mutable list of models.
struct RemoteModelAccess: Equatable {
    private let currentAgentID: String?
    private let canEdit: Bool
    private let canSwitchAgent: Bool
    private let allowedAgents: Set<String>?
    private let allowedModels: Set<String>?

    init(
        currentAgentID: String?,
        controls: RemoteSessionConfigurationControls?,
        supportsStartSelection: Bool,
        isEnabled: Bool
    ) {
        self.currentAgentID = currentAgentID
        canEdit = isEnabled && (controls?.model.isMutable ?? supportsStartSelection)
        canSwitchAgent = controls?.agent.isMutable ?? supportsStartSelection
        allowedAgents = controls.map { Set($0.agent.allowedValueIDs) }
        allowedModels = controls.map { Set($0.model.allowedValueIDs) }
    }

    func allows(_ modelID: String, for agentID: String) -> Bool {
        guard canEdit else { return false }
        if agentID == currentAgentID { return allowedModels?.contains(modelID) ?? true }
        return canSwitchAgent && (allowedAgents?.contains(agentID) ?? true)
    }
}

/// Store identifiers only. Display names and permissions always come from the active host.
@MainActor @Observable
final class RemoteModelShortcuts {
    private struct State: Codable {
        var favorites: [RemoteModelID] = []
        var recent: [RemoteModelID] = []
    }

    private let defaults: UserDefaults?
    private let key = "RepoPromptRemote.modelShortcuts"
    private var state: State

    init(defaults: UserDefaults?) {
        self.defaults = defaults
        state = defaults?.data(forKey: key).flatMap { try? JSONDecoder().decode(State.self, from: $0) } ?? State()
    }

    var favorites: [RemoteModelID] { state.favorites }
    var recent: [RemoteModelID] { state.recent }

    func toggleFavorite(_ id: RemoteModelID) {
        if state.favorites.contains(id) {
            state.favorites.removeAll { $0 == id }
        } else {
            state.favorites.insert(id, at: 0)
        }
        save()
    }

    func remember(_ id: RemoteModelID) {
        guard state.recent.first != id else { return }
        state.recent.removeAll { $0 == id }
        state.recent.insert(id, at: 0)
        state.recent = Array(state.recent.prefix(4))
        save()
    }

    func clear() {
        state = State()
        defaults?.removeObject(forKey: key)
    }

    private func save() {
        if let data = try? JSONEncoder().encode(state) { defaults?.set(data, forKey: key) }
    }
}

struct RemoteModelCatalog {
    /// Reuse the search index across menu openings and transcript updates.
    /// Permissions belong to the current chat and can change without a catalog refresh.
    @MainActor final class Cache {
        private var entry: (agents: [RemoteAgentDescriptor], access: RemoteModelAccess, catalog: RemoteModelCatalog)?

        func catalog(agents: [RemoteAgentDescriptor], access: RemoteModelAccess) -> RemoteModelCatalog {
            if let entry, entry.access == access, entry.agents == agents { return entry.catalog }
            let catalog = RemoteModelCatalog(agents: agents, canSelect: access.allows)
            entry = (agents, access, catalog)
            return catalog
        }
    }

    struct Provider: Identifiable {
        let id: String
        let name: String
    }

    struct Choice: Identifiable {
        let id: RemoteModelID
        let name: String
        let provider: Provider
        let showsModelID: Bool

        var detail: String {
            showsModelID ? "\(provider.name) · \(id.modelID)" : provider.name
        }

        fileprivate let names: [String]
        fileprivate let words: Set<String>
        fileprivate let providerNames: [String]
    }

    let providers: [Provider]
    let choices: [Choice]
    private let choicesByID: [RemoteModelID: Choice]

    init(agents: [RemoteAgentDescriptor], canSelect: (String, String) -> Bool) {
        var providers: [Provider] = []
        var choices: [Choice] = []
        var seen = Set<RemoteModelID>()
        let available = agents.filter(\.isAvailable)
        let providersByName = Dictionary(grouping: available, by: \.displayName)
        for agent in available {
            let models = (agent.modelDescriptors ?? []).compactMap { model -> (id: RemoteModelID, name: String)? in
                let id = RemoteModelID(agentID: agent.id, modelID: model.id)
                guard model.isAvailable, canSelect(model.id, agent.id), seen.insert(id).inserted else { return nil }
                return (id, RemoteLaunchSelection.modelLabel(model.displayName))
            }
            guard !models.isEmpty else { continue }
            let distinguish = (providersByName[agent.displayName]?.count ?? 0) > 1
            let provider = Provider(
                id: agent.id, name: distinguish ? "\(agent.displayName) · \(agent.id)" : agent.displayName
            )
            if !providers.contains(where: { $0.id == agent.id }) { providers.append(provider) }
            let providerNames = [agent.displayName, agent.id].map(Self.compact)
            let modelNames = Dictionary(grouping: models, by: \.name)
            for model in models {
                let fields = [model.name, model.id.modelID].map(Self.tokens)
                choices.append(Choice(
                    id: model.id,
                    name: model.name,
                    provider: provider,
                    showsModelID: (modelNames[model.name]?.count ?? 0) > 1,
                    names: fields.map { $0.joined() },
                    words: Set(fields.joined()),
                    providerNames: providerNames
                ))
            }
        }
        self.providers = providers
        self.choices = choices
        choicesByID = Dictionary(uniqueKeysWithValues: choices.map { ($0.id, $0) })
    }

    func contains(_ id: RemoteModelID) -> Bool { choicesByID[id] != nil }

    func quickAccess(current: RemoteModelID?, favorites: [RemoteModelID], recent: [RemoteModelID]) -> [Choice] {
        var seen = Set<RemoteModelID>()
        let first = ([current].compactMap { $0 } + favorites).compactMap { id in
            seen.insert(id).inserted ? choicesByID[id] : nil
        }
        let previous = recent.compactMap { id in
            seen.insert(id).inserted ? choicesByID[id] : nil
        }
        return first + previous.prefix(3)
    }

    /// Match words in any order, across provider, display name and raw model ID.
    /// Compact each term so typing "gpt63 east" also finds "GPT-6.3 Astra East".
    func matches(query: String, providerID: String?) -> [Choice] {
        let scoped = providerID.map { id in choices.filter { $0.id.agentID == id } } ?? choices
        let terms = query.split(whereSeparator: \.isWhitespace).map { Self.compact(String($0)) }.filter { !$0.isEmpty }
        guard !terms.isEmpty else { return scoped }
        let exact = terms.joined()
        return scoped.compactMap { choice -> (choice: Choice, score: Int)? in
            if choice.names.contains(exact) { return (choice, Int.max) }
            var score = 0
            for term in terms {
                if choice.words.contains(term) {
                    score += 3
                } else if choice.names.contains(where: { $0.hasPrefix(term) }) {
                    score += 2
                } else if choice.names.contains(where: { $0.contains(term) }) {
                    score += 1
                } else if !choice.providerNames.contains(where: { $0.contains(term) }) {
                    return nil
                }
            }
            return (choice, score)
        }
        .sorted { $0.score > $1.score }
        .map(\.choice)
    }

    private static func tokens(_ text: String) -> [String] {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: .current)
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
    }

    private static func compact(_ text: String) -> String { tokens(text).joined() }
}
