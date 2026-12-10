#if os(iOS)
import CoreModels
import ProviderGuangya
import SwiftUI

enum PlozziOSGuangyaMetadataCopy {
    static func title(locale: Locale) -> LocalizedStringResource {
        usesSimplifiedChinese(locale) ? "重新匹配" : "Match TMDB"
    }

    static func usesSimplifiedChinese(_ locale: Locale) -> Bool {
        locale.language.languageCode?.identifier == "zh"
            && locale.language.script?.identifier != "Hant"
            && !["TW", "HK", "MO"].contains(locale.region?.identifier ?? "")
    }
}

struct PlozziOSGuangyaMetadataPicker: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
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
                    Picker(selection: $searchesByID) {
                        Text(copy("Title", "片名")).tag(false)
                        Text("TMDB ID").tag(true)
                    } label: {
                        Text(copy("Search", "搜索"))
                    }
                    .pickerStyle(.segmented)
                    HStack {
                        TextField(text: $query) {
                            Text(searchesByID ? "TMDB ID" : copy("Title", "片名"))
                        }
                        .keyboardType(searchesByID ? .numberPad : .default)
                        .submitLabel(.search)
                        .onSubmit(beginSearch)
                        Button(action: beginSearch) {
                            Label {
                                Text(copy("Search", "搜索"))
                            } icon: {
                                Image(systemName: "magnifyingglass")
                            }
                        }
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
                        Text(copy("No matching titles", "没有找到匹配的影片或剧集"))
                            .foregroundStyle(.secondary)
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
                    ProgressView { Text(copy("Loading", "正在搜索")) }
                }
            }
            .disabled(applying != nil)
            .navigationTitle(Text(PlozziOSGuangyaMetadataCopy.title(locale: locale)))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: {
                        Label {
                            Text(copy("Close", "关闭"))
                        } icon: {
                            Image(systemName: "xmark")
                        }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if applying != nil {
                        ProgressView().accessibilityLabel(Text(copy("Loading", "正在保存")))
                    } else {
                        Button { applying = selected } label: {
                            Text(copy("Apply", "确认匹配"))
                        }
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
                    ? copy("Wait for the library scan to finish, then try again.", "请等待资料库扫描完成后重试。")
                    : copy("Couldn’t load TMDB matches.", "无法获取 TMDB 搜索结果。")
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
                    ? copy("Wait for the library scan to finish, then try again.", "请等待资料库扫描完成后重试。")
                    : copy("Couldn’t save the TMDB match.", "无法保存 TMDB 匹配。")
            }
        }
    }

    private func copy(_ standard: LocalizedStringResource, _ simplifiedChinese: LocalizedStringResource) -> LocalizedStringResource {
        PlozziOSGuangyaMetadataCopy.usesSimplifiedChinese(locale) ? simplifiedChinese : standard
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
