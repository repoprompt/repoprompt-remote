import Foundation

public struct RemoteReasoningEffortDescriptor: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let displayName: String

    public init(id: String, displayName: String) {
        self.id = id
        self.displayName = displayName
    }
}

public struct RemoteModelDescriptor: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let displayName: String
    public let isAvailable: Bool
    public let reasoningEfforts: [RemoteReasoningEffortDescriptor]
    public let defaultReasoningEffortID: String?

    public init(
        id: String,
        displayName: String,
        isAvailable: Bool = true,
        reasoningEfforts: [RemoteReasoningEffortDescriptor] = [],
        defaultReasoningEffortID: String? = nil
    ) {
        self.id = id
        self.displayName = displayName
        self.isAvailable = isAvailable
        self.reasoningEfforts = reasoningEfforts
        self.defaultReasoningEffortID = defaultReasoningEffortID
    }
}

public struct RemoteToolSettingDescriptor: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let displayName: String
    public let category: String
    public let isEnabled: Bool
    public let isMutable: Bool
    public let isRequired: Bool

    public init(id: String, displayName: String, category: String, isEnabled: Bool, isMutable: Bool = true, isRequired: Bool = false) {
        self.id = id
        self.displayName = displayName
        self.category = category
        self.isEnabled = isEnabled
        self.isMutable = isMutable
        self.isRequired = isRequired
    }
}

public struct RemoteToolCatalog: Codable, Sendable, Equatable {
    public let providerID: String
    public let revision: Int
    public let settings: [RemoteToolSettingDescriptor]
    public let isMutable: Bool
    public let unavailableReason: String?

    public init(providerID: String, revision: Int, settings: [RemoteToolSettingDescriptor], isMutable: Bool, unavailableReason: String? = nil) {
        self.providerID = providerID
        self.revision = revision
        self.settings = settings
        self.isMutable = isMutable
        self.unavailableReason = unavailableReason
    }
}

public struct RemoteToolMutation: Codable, Sendable, Equatable {
    public let settingID: String
    public let enabled: Bool
    public let expectedRevision: Int

    public init(settingID: String, enabled: Bool, expectedRevision: Int) {
        self.settingID = settingID
        self.enabled = enabled
        self.expectedRevision = expectedRevision
    }
}

public struct RemoteCatalogMetadata: Codable, Sendable, Equatable {
    public let defaultAgentID: String?
    public let defaultSelection: RemoteAgentSelection?
    public let toolCatalog: RemoteToolCatalog?
    public let supportsStartSelection: Bool
    public let supportsSessionConfiguration: Bool
    public let supportsAttachments: Bool?
    public let supportsWorkspaceVoice: Bool?
    public let supportsWorkspaceVoiceRecovery: Bool?

    public init(
        defaultAgentID: String? = nil,
        defaultSelection: RemoteAgentSelection? = nil,
        toolCatalog: RemoteToolCatalog? = nil,
        supportsStartSelection: Bool = false,
        supportsSessionConfiguration: Bool = false,
        supportsAttachments: Bool? = nil,
        supportsWorkspaceVoice: Bool? = nil,
        supportsWorkspaceVoiceRecovery: Bool? = nil
    ) {
        self.defaultAgentID = defaultAgentID
        self.defaultSelection = defaultSelection
        self.toolCatalog = toolCatalog
        self.supportsStartSelection = supportsStartSelection
        self.supportsSessionConfiguration = supportsSessionConfiguration
        self.supportsAttachments = supportsAttachments
        self.supportsWorkspaceVoice = supportsWorkspaceVoice
        self.supportsWorkspaceVoiceRecovery = supportsWorkspaceVoiceRecovery
    }
}

public struct RemoteSelectionControl: Codable, Sendable, Equatable {
    public let isMutable: Bool
    public let allowedValueIDs: [String]
    public let unavailableReason: String?

    public init(
        isMutable: Bool,
        allowedValueIDs: [String] = [],
        unavailableReason: String? = nil
    ) {
        self.isMutable = isMutable
        self.allowedValueIDs = allowedValueIDs
        self.unavailableReason = unavailableReason
    }
}

public struct RemoteSessionConfigurationControls: Codable, Sendable, Equatable {
    public let agent: RemoteSelectionControl
    public let model: RemoteSelectionControl
    public let reasoningEffort: RemoteSelectionControl

    public init(
        agent: RemoteSelectionControl,
        model: RemoteSelectionControl,
        reasoningEffort: RemoteSelectionControl
    ) {
        self.agent = agent
        self.model = model
        self.reasoningEffort = reasoningEffort
    }
}

public struct RemoteAgentSelection: Codable, Sendable, Equatable {
    public let agentID: String
    public let modelID: String
    public let reasoningEffort: String?

    public init(agentID: String, modelID: String, reasoningEffort: String? = nil) {
        self.agentID = agentID
        self.modelID = modelID
        self.reasoningEffort = reasoningEffort
    }
}

public struct RemoteWorkflowDescriptor: Codable, Sendable, Equatable {
    public let id: String
    public let displayName: String
    public let isBuiltIn: Bool
    public let requiredAuthority: RemoteAuthorityLevel
    public let iconName: String?
    public let accentColorHex: String?
    public let descriptionText: String?
    public let featuredRank: Int?

    public init(
        id: String,
        displayName: String,
        isBuiltIn: Bool,
        requiredAuthority: RemoteAuthorityLevel = .control,
        iconName: String? = nil,
        accentColorHex: String? = nil,
        descriptionText: String? = nil,
        featuredRank: Int? = nil
    ) {
        self.id = id
        self.displayName = displayName
        self.isBuiltIn = isBuiltIn
        self.requiredAuthority = requiredAuthority
        self.iconName = iconName
        self.accentColorHex = accentColorHex
        self.descriptionText = descriptionText
        self.featuredRank = featuredRank
    }
}

public struct RemoteAgentDescriptor: Codable, Sendable, Equatable {
    public let id: String
    public let displayName: String
    /// Legacy raw model identifiers retained for protocol-v1 clients.
    public let models: [String]
    public let isAvailable: Bool
    /// Typed, display-ready model metadata. Absent when connected to an older Mac.
    public let modelDescriptors: [RemoteModelDescriptor]?
    public let defaultModelID: String?

    public init(
        id: String,
        displayName: String,
        models: [String] = [],
        isAvailable: Bool,
        modelDescriptors: [RemoteModelDescriptor]? = nil,
        defaultModelID: String? = nil
    ) {
        self.id = id
        self.displayName = displayName
        self.models = models
        self.isAvailable = isAvailable
        self.modelDescriptors = modelDescriptors
        self.defaultModelID = defaultModelID
    }
}

public struct RemoteCatalogPayload: Codable, Sendable, Equatable {
    public let workflows: [RemoteWorkflowDescriptor]
    public let agents: [RemoteAgentDescriptor]
    public let metadata: RemoteCatalogMetadata?

    public init(
        workflows: [RemoteWorkflowDescriptor] = [],
        agents: [RemoteAgentDescriptor] = [],
        metadata: RemoteCatalogMetadata? = nil
    ) {
        self.workflows = workflows
        self.agents = agents
        self.metadata = metadata
    }
}
