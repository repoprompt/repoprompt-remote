import SwiftUI

struct RemoteModelPicker: View {
    enum Mode: Identifiable {
        case browse, search
        var id: Self { self }
    }

    let mode: Mode
    let catalog: RemoteModelCatalog
    let current: RemoteModelID?
    let shortcuts: RemoteModelShortcuts
    let onSelect: (RemoteModelID) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var providerID: String?
    @State private var detent = PresentationDetent.fraction(0.72)
    @FocusState private var searchFocused: Bool

    // Keep rows under the user's finger when a star is toggled. Reorder on the next presentation.
    @State private var initialFavorites: [RemoteModelID]?

    private var isSearching: Bool {
        !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        let results = catalog.matches(query: query, providerID: providerID)
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                if catalog.providers.count > 1 {
                    ScrollView(.horizontal) {
                        HStack(spacing: 3) {
                            providerButton("All", id: nil)
                            ForEach(catalog.providers) { provider in
                                providerButton(provider.name, id: provider.id)
                            }
                        }
                        .padding(.leading, 8)
                    }
                    .scrollIndicators(.hidden)
                } else {
                    Text("Model").font(.footnote.weight(.semibold)).padding(.leading, 12)
                    Spacer()
                }
                Button { dismiss() } label: {
                    Image(systemName: "xmark")
                        .font(.footnote.weight(.semibold))
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Done")
                .keyboardShortcut(.cancelAction)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if isSearching || providerID != nil {
                        ForEach(results) { choice in
                            modelRow(choice, showProvider: providerID == nil && catalog.providers.count > 1)
                        }
                    } else {
                        browseSections
                    }
                }
                .padding(.horizontal, 6)
            }
            .id(providerID)
            .scrollDismissesKeyboard(.interactively)
            .overlay {
                if results.isEmpty { emptyResults }
            }
            RemoteSearchField(
                title: "Search models or providers", text: $query, focus: $searchFocused,
                singleMatch: isSearching && results.count == 1
            ) {
                if isSearching, results.count == 1, let only = results.first {
                    choose(only.id)
                } else {
                    searchFocused = false
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
        }
        .onAppear {
            guard initialFavorites == nil else { return }
            initialFavorites = shortcuts.favorites
            if mode == .search { searchFocused = true }
        }
        .onChange(of: catalog.providers.map(\.id)) { _, ids in
            if let providerID, !ids.contains(providerID) { self.providerID = nil }
        }
        .onChange(of: searchFocused) { _, focused in
            if focused { detent = .large }
        }
        .sensoryFeedback(.selection, trigger: providerID)
        .sensoryFeedback(.selection, trigger: shortcuts.favorites)
        .frame(idealWidth: 354, idealHeight: 436)
        .presentationCompactAdaptation(.sheet)
        .presentationDetents([.fraction(0.72), .large], selection: $detent)
        .presentationDragIndicator(.visible)
    }

    @ViewBuilder
    private var browseSections: some View {
        let quick = catalog.quickAccess(
            current: current, favorites: initialFavorites ?? shortcuts.favorites, recent: shortcuts.recent
        )
        let quickIDs = Set(quick.map(\.id))
        let remaining = Dictionary(grouping: catalog.choices.filter { !quickIDs.contains($0.id) }, by: \.id.agentID)
        ForEach(quick) { choice in
            modelRow(choice, showProvider: catalog.providers.count > 1)
        }
        ForEach(catalog.providers) { provider in
            if let choices = remaining[provider.id] {
                if catalog.providers.count > 1 {
                    Text(provider.name)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.top, 5)
                        .accessibilityAddTraits(.isHeader)
                }
                ForEach(choices) { choice in
                    modelRow(choice, showProvider: false)
                }
            }
        }
    }

    private func modelRow(_ choice: RemoteModelCatalog.Choice, showProvider: Bool) -> some View {
        let selected = choice.id == current
        let favorite = shortcuts.favorites.contains(choice.id)
        return HStack(spacing: 0) {
            Button { choose(choice.id) } label: {
                HStack(spacing: 6) {
                    VStack(alignment: .leading, spacing: 0) {
                        Text(choice.name)
                            .font(.footnote.weight(selected ? .semibold : .regular))
                        if showProvider {
                            Text(choice.provider.name)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        if choice.showsModelID {
                            Text(choice.id.modelID)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                        }
                    }
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    if selected {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(Color.remoteWarmOrange)
                            .accessibilityHidden(true)
                    }
                }
                .padding(.leading, 8)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityHint(selected ? "Closes the model picker" : "Selects this model")

            Button {
                shortcuts.toggleFavorite(choice.id)
            } label: {
                Image(systemName: favorite ? "star.fill" : "star")
                    .font(.footnote)
                    .foregroundStyle(favorite ? Color.remoteWarmOrange : Color.secondary)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(favorite ? "Remove \(choice.name) from favorites" : "Add \(choice.name) to favorites")
            .accessibilityValue(choice.detail)
        }
        .font(.footnote)
        .background(selected ? Color.remoteWarmOrange.opacity(0.1) : .clear, in: RoundedRectangle(cornerRadius: 8))
    }

    private func providerButton(_ name: String, id: String?) -> some View {
        let selected = providerID == id
        return Button { providerID = id } label: {
            Text(name)
                .font(.caption.weight(.medium))
                .foregroundStyle(selected ? Color.black : Color.primary)
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(selected ? Color.remoteOrangeFill : Color.clear, in: Capsule())
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var emptyResults: some View {
        VStack(spacing: 4) {
            Text(catalog.choices.isEmpty ? "Model selection unavailable" : "No matching models")
                .foregroundStyle(.secondary)
            if !catalog.choices.isEmpty {
                Button("Show all models") {
                    query = ""
                    providerID = nil
                }
                .frame(minHeight: 44)
            }
        }
        .font(.footnote)
    }

    private func choose(_ id: RemoteModelID) {
        guard catalog.contains(id) else { return }
        if id != current { onSelect(id) }
        dismiss()
    }
}
