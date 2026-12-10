#if os(iOS)
import CoreModels
import CoreUI
import FeatureHomeCore
import ProviderGuangya
import SwiftUI

struct GuangyaBrowseFilesLink: View {
    let appModel: PlozziOSAppModel
    let provider: GuangyaProvider

    var body: some View {
        let root = provider.fileBrowserLibrary
        SettingsPageLink {
            GuangyaFolderView(
                appModel: appModel, provider: provider,
                route: PlozziOSLibraryRoute(library: root, accountID: root.sourceAccountID), title: root.title
            )
            .plozziOSLibraryDestination(appModel: appModel)
        } label: {
            Label("Browse Files", systemImage: "folder")
        }
    }
}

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
    @State private var showsLibraryTypes = false
    @State private var changingLibrary = false
    @State private var libraryError: String?

    private var mounts: [GuangyaLibraryMount] {
        _ = appModel.guangyaSource.mountRevision
        return provider.libraryMounts
    }

    private var sourceIsCurrent: Bool {
        guard appModel.isActiveProfileAuthorized, !appModel.isOfflineMode,
              let accountID = route.accountID ?? provider.rootLibrary.sourceAccountID else { return false }
        return appModel.accountsProviders.provider(forAccountID: accountID) as? GuangyaProvider === provider
    }

    var body: some View {
        ScrollView {
            if sourceIsCurrent {
                SettingsSectionGroup("Libraries") {
                    ForEach(mounts, id: \.folderID) { mount in
                        let mountedLibrary = mount.library(accountID: route.accountID ?? provider.rootLibrary.sourceAccountID ?? "")
                        NavigationLink(value: PlozziOSLibraryRoute(
                            library: mountedLibrary, accountID: mountedLibrary.sourceAccountID
                        )) {
                            Label { Text(verbatim: mountedLibrary.title) } icon: { Image(systemName: "rectangle.stack") }
                        }
                        .settingsActionRow()
                        if let statusID = provider.catalogStatusID(for: mountedLibrary.id) {
                            ShareScanProgressBanner(status: appModel.shareScanStatus, shareID: statusID)
                        }
                        Button {
                            updateLibrary { try await appModel.rescanGuangyaLibrary(mount, provider: provider) }
                        } label: {
                            Label("Scan Now", systemImage: "arrow.clockwise")
                        }
                        .settingsActionRow()
                        .disabled(changingLibrary)
                    }
                    Button {
                        showsLibraryTypes = true
                    } label: {
                        Label("Use This Folder", systemImage: "folder.badge.plus")
                    }
                    .settingsActionRow()
                    .disabled(changingLibrary)
                    if changingLibrary { ProgressView() }
                    if let libraryError { InlineErrorMessage(Text(verbatim: libraryError)) }
                }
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
                                playback = PlozziOSPlaybackRequest(resolvedLinkItem: item, usesRecentSourcePosition: true)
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
        .confirmationDialog("Libraries", isPresented: $showsLibraryTypes, titleVisibility: .visible) {
            Button("Movies") { chooseLibrary(.movies) }
            Button("TV Shows") { chooseLibrary(.tvShows) }
        }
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

    private func chooseLibrary(_ content: GuangyaLibraryMount.Content) {
        let libraryTitle: String
        if route.containerID == GuangyaProvider.rootID {
            libraryTitle = content == .movies ? String(localized: "Movies") : String(localized: "TV Shows")
        } else {
            libraryTitle = title
        }
        let mount = GuangyaLibraryMount(folderID: route.containerID, title: libraryTitle, content: content)
        updateLibrary { try await appModel.configureGuangyaLibrary(mount, provider: provider) }
    }

    private func updateLibrary(_ action: @escaping @MainActor () async throws -> Void) {
        guard sourceIsCurrent, !changingLibrary else { return }
        changingLibrary = true
        libraryError = nil
        Task { @MainActor in
            defer { changingLibrary = false }
            do { try await action() }
            catch is CancellationError { return }
            catch {
                if sourceIsCurrent { libraryError = error.localizedDescription }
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
/// Keep per-file scan progress out of the Home view's observation scope.
struct GuangyaCatalogHomeRefresh: View {
    let catalogKeys: Set<String>
    let status: ShareScanStatusModel
    let viewModel: HomeViewModel
    let isVisible: Bool
    @State private var deliveredChange: Date?

    var body: some View {
        let change = isVisible ? catalogKeys.compactMap { status.state(forShareID: $0)?.lastChangeAt }.max() : nil
        Color.clear.frame(width: 0, height: 0).task(id: change) {
            guard let change, deliveredChange != change else { return }
            await viewModel.load(showLoadingState: false)
            if !Task.isCancelled { deliveredChange = change }
        }
    }
}
#endif
