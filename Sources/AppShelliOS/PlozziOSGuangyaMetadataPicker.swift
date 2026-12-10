#if os(iOS)
import CoreModels
import ProviderGuangya
import SwiftUI

struct PlozziOSGuangyaMetadataPicker: View {
    @Environment(\.dismiss) private var dismiss
    @State private var query: String
    @State private var searchesByID = false
    @State private var request: SearchRequest?
    @State private var results: [MediaItem]?
    @State private var selected: MediaItem?
    @State private var applying: MediaItem?
    @State private var error: LocalizedStringResource?

    private struct SearchRequest: Identifiable {
        let id = UUID()
        let query: String
        let byID: Bool
    }

    let target: MediaItem
    let provider: GuangyaProvider
    let isCurrent: @MainActor @Sendable () -> Bool
    let onApplied: () -> Void

    init(
        target: MediaItem,
        provider: GuangyaProvider,
        isCurrent: @escaping @MainActor @Sendable () -> Bool,
        onApplied: @escaping () -> Void
    ) {
        self.target = target
        self.provider = provider
        self.isCurrent = isCurrent
        self.onApplied = onApplied
        _query = State(initialValue: target.title)
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Picker("Search", selection: $searchesByID) {
                        Text("Title").tag(false)
                        Text("TMDB ID").tag(true)
                    }
                    .pickerStyle(.segmented)
                    HStack {
                        TextField(searchesByID ? "TMDB ID" : "Title", text: $query)
                            .keyboardType(searchesByID ? .numberPad : .default)
                            .submitLabel(.search)
                            .onSubmit(beginSearch)
                        Button("Search", systemImage: "magnifyingglass", action: beginSearch)
                            .labelStyle(.iconOnly)
                            .buttonStyle(.borderless)
                            .disabled(query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
                if let error {
                    Text(error).foregroundStyle(.secondary)
                }
                if let results {
                    if results.isEmpty {
                        ContentUnavailableView("No matching titles", systemImage: "magnifyingglass")
                    } else {
                        ForEach(results) { item in
                            Button { selected = item } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(verbatim: item.title).font(.headline)
                                        if let original = item.originalTitle, original != item.title {
                                            Text(verbatim: original).foregroundStyle(.secondary)
                                        }
                                        if let year = item.productionYear {
                                            Text(verbatim: String(year)).foregroundStyle(.secondary)
                                        }
                                    }
                                    Spacer()
                                    if selected?.id == item.id {
                                        Image(systemName: "checkmark")
                                            .foregroundStyle(Color.accentColor)
                                    }
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(selected?.id == item.id ? .isSelected : [])
                        }
                    }
                } else if request != nil && error == nil {
                    ProgressView("Loading")
                }
            }
            .disabled(applying != nil)
            .navigationTitle("Match TMDB")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close", systemImage: "xmark") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if applying != nil {
                        ProgressView().accessibilityLabel("Loading")
                    } else {
                        Button("Apply") { applying = selected }
                            .disabled(selected == nil)
                    }
                }
            }
        }
        .onChange(of: searchesByID) {
            query = searchesByID ? "" : target.title
            request = nil
            results = nil
            selected = nil
            error = nil
        }
        .task(id: request?.id) {
            guard let request, isCurrent() else { return }
            do {
                let matches = try await provider.searchTMDbMatches(request.query, byID: request.byID, for: target)
                guard !Task.isCancelled, isCurrent() else { return }
                results = matches
            } catch {
                guard !Task.isCancelled, isCurrent() else { return }
                self.error = (error as? AppError) == .conflict
                    ? "Wait for the library scan to finish, then try again."
                    : "Couldn’t load TMDB matches."
            }
        }
        .task(id: applying?.id) {
            guard let applying, isCurrent() else { return }
            error = nil
            do {
                try await provider.applyTMDbMatch(applying, to: target, isCurrent: isCurrent)
                guard !Task.isCancelled, isCurrent() else { return }
                onApplied()
            } catch {
                guard !Task.isCancelled, isCurrent() else { return }
                self.applying = nil
                self.error = (error as? AppError) == .conflict
                    ? "Wait for the library scan to finish, then try again."
                    : "Couldn’t save the TMDB match."
            }
        }
    }

    private func beginSearch() {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, applying == nil else { return }
        error = nil
        selected = nil
        results = nil
        request = SearchRequest(query: text, byID: searchesByID)
    }
}
#endif
