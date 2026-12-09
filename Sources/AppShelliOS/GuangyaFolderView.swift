#if os(iOS)
import CoreModels
import CoreUI
import ProviderGuangya
import SwiftUI

struct GuangyaFolderView: View {
    let appModel: PlozziOSAppModel
    let provider: GuangyaProvider
    let route: PlozziOSLibraryRoute
    let title: String
    @State private var items: [MediaItem] = []
    @State private var page = 0
    @State private var reload = 0
    @State private var isLoading = true
    @State private var hasMore = false
    @State private var errorText: String?
    @State private var playback: PlozziOSPlaybackRequest?

    private var sourceIsCurrent: Bool {
        guard appModel.isActiveProfileAuthorized, !appModel.isOfflineMode,
              let accountID = route.accountID ?? provider.rootLibrary.sourceAccountID else { return false }
        return appModel.accountsProviders.provider(forAccountID: accountID) as? GuangyaProvider === provider
    }

    var body: some View {
        ScrollView {
            if sourceIsCurrent {
                SettingsSectionGroup {
                    ForEach(items) { item in
                        if item.kind == .folder {
                            NavigationLink(value: PlozziOSLibraryRoute(
                                library: MediaLibrary(id: item.id, title: item.title, kind: .folder),
                                accountID: item.sourceAccountID
                            )) {
                                Label { Text(verbatim: item.title) } icon: { Image(systemName: "folder") }
                            }
                            .settingsActionRow()
                        } else {
                            Button {
                                guard sourceIsCurrent else { return }
                                playback = PlozziOSPlaybackRequest(resolvedLinkItem: item)
                            } label: {
                                Label { Text(verbatim: item.title) } icon: { Image(systemName: "play.rectangle") }
                            }
                            .settingsActionRow()
                        }
                    }
                    if isLoading {
                        ProgressView()
                    } else if let errorText {
                        InlineErrorMessage(Text(verbatim: errorText))
                        Button("Try Again") { reload += 1 }.settingsActionRow()
                    } else if hasMore {
                        Button("下一页") { page += 1 }.settingsActionRow()
                    } else if items.isEmpty {
                        Text("此目录没有可播放的视频或子目录。")
                    }
                }
            } else {
                ContentUnavailableView("Source unavailable", systemImage: "lock")
            }
        }
        .settingsPageSurface(horizontalInset: 20)
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .task(id: Fetch(page: page, reload: reload)) { await readPage(page) }
        .onChange(of: sourceIsCurrent) { _, current in
            if !current { playback = nil }
        }
        .plozziOSPlayerCover(item: $playback, orientation: appModel.settings.playback.settings.orientation,
                             versionSelectionMode: appModel.settings.playback.settings.versionSelectionMode) { request, orientation in
            if sourceIsCurrent {
                PlozziOSPlayerView(request: request, provider: provider, orientation: orientation)
            }
        }
    }

    private struct Fetch: Hashable {
        let page: Int
        let reload: Int
    }

    private func readPage(_ page: Int) async {
        guard sourceIsCurrent else { return }
        isLoading = true
        errorText = nil
        do {
            let response = try await provider.folder(route.containerID, page: page)
            try Task.checkCancellation()
            guard sourceIsCurrent, self.page == page else { return }
            var seen = Set(items.map(\.id))
            items += response.items.filter { ($0.kind == .folder || $0.kind == .movie) && seen.insert($0.id).inserted }
            hasMore = response.hasMore
            isLoading = false
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, sourceIsCurrent, self.page == page else { return }
            errorText = error.localizedDescription
            isLoading = false
        }
    }
}
#endif
