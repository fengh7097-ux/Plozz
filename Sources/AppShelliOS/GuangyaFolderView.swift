#if os(iOS)
import CoreModels
import CoreNetworking
import CoreUI
import FeatureHomeCore
import Foundation
import Observation
import ProviderGuangya
import SwiftUI

struct GuangyaBrowseFilesLink: View {
    let appModel: PlozziOSAppModel
    let provider: GuangyaProvider
    var librarySelectionID: UUID?

    var body: some View {
        let root = provider.fileBrowserLibrary
        SettingsPageLink {
            GuangyaFolderView(
                appModel: appModel, provider: provider,
                route: PlozziOSLibraryRoute(library: root, accountID: root.sourceAccountID), title: root.title,
                librarySelectionID: librarySelectionID
            )
        } label: {
            Label("Browse Files", systemImage: "folder")
        }
    }
}

@MainActor
@Observable
final class GuangyaFolderSelection {
    struct Folder: Identifiable {
        let id: String
        let title: String
        let ancestors: [String]
        var parentTitle: String? = nil
    }

    let generation: Int
    let librarySelectionID: UUID?
    private(set) var folders: [Folder] = []
    var isSelecting = false
    var isUpdating = false

    init(generation: Int, librarySelectionID: UUID?) {
        self.generation = generation
        self.librarySelectionID = librarySelectionID
    }

    func contains(_ id: String) -> Bool { folders.contains(where: { $0.id == id }) }

    func includesAncestor(of folder: Folder) -> Bool {
        folders.contains { folder.ancestors.contains($0.id) }
    }

    func toggle(_ folder: Folder) {
        guard !includesAncestor(of: folder) else { return }
        if let index = folders.firstIndex(where: { $0.id == folder.id }) {
            folders.remove(at: index)
        } else {
            folders.removeAll { $0.ancestors.contains(folder.id) }
            folders.append(folder)
        }
    }

    func clear() {
        folders = []
        isSelecting = false
    }
}

struct GuangyaFolderView: View {
    let appModel: PlozziOSAppModel
    let provider: GuangyaProvider
    let route: PlozziOSLibraryRoute
    let title: String
    let ancestors: [String]
    let parentTitle: String?
    @State private var selection: GuangyaFolderSelection
    @State private var items: [MediaItem] = []
    @State private var page = 0
    @State private var reload = 0
    @State private var isLoading = true
    @State private var hasMore = false
    @State private var errorText: String?
    @State private var playback: PlozziOSPlaybackRequest?
    @State private var throughputItem: MediaItem?
    @State private var foldersToMount: [GuangyaFolderSelection.Folder] = []
    @State private var showsLibraryTypes = false
    @State private var mountToRemove: GuangyaLibraryMount?
    @State private var showsRemoval = false
    @State private var libraryError: String?
    @Environment(\.locale) private var locale

    init(
        appModel: PlozziOSAppModel, provider: GuangyaProvider, route: PlozziOSLibraryRoute, title: String,
        librarySelectionID: UUID? = nil, selection: GuangyaFolderSelection? = nil,
        ancestors: [String] = [], parentTitle: String? = nil
    ) {
        self.appModel = appModel
        self.provider = provider
        self.route = route
        self.title = title
        self.ancestors = ancestors
        self.parentTitle = parentTitle
        _selection = State(initialValue: selection ?? GuangyaFolderSelection(
            generation: appModel.profiles.selectionGeneration, librarySelectionID: librarySelectionID
        ))
    }

    private var isRoot: Bool { route.containerID == GuangyaProvider.rootID }

    private var mounts: [GuangyaLibraryMount] {
        _ = appModel.guangyaSource.mountRevision
        return provider.libraryMounts
    }

    private var sourceIsCurrent: Bool {
        appModel.canBrowseGuangya(provider, generation: selection.generation, selectionID: selection.librarySelectionID)
    }

    private var mayManage: Bool {
        sourceIsCurrent && appModel.permitsSourceSetup(generation: selection.generation)
    }

    private var mayPlay: Bool {
        sourceIsCurrent && selection.librarySelectionID == nil
    }

    private var fetch: Fetch {
        Fetch(allowed: sourceIsCurrent, page: page, reload: reload)
    }

    var body: some View {
        let request = fetch
        ScrollView {
            if sourceIsCurrent {
                if isRoot, !selection.isSelecting, !mounts.isEmpty {
                    SettingsSectionGroup("Libraries") {
                        ForEach(mounts, id: \.folderID) { mount in mountedLibraryRow(mount) }
                    }
                }
                if mayManage { selectionActions }
                SettingsSectionGroup("Folders") {
                    ForEach(items) { item in folderEntry(item) }
                    directoryStatus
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
        .confirmationDialog("Remove", isPresented: $showsRemoval, titleVisibility: .visible, presenting: mountToRemove) { mount in
            Button("Remove", role: .destructive) {
                updateLibrary {
                    try await appModel.removeGuangyaLibrary(mount, provider: provider, generation: selection.generation)
                }
            }
        } message: { mount in
            Text(verbatim: mount.title)
        }
        .task(id: request) { await readPage(request) }
        .onChange(of: sourceIsCurrent) { _, current in
            if !current {
                playback = nil
                throughputItem = nil
                selection.clear()
                items = []
                page = 0
                hasMore = false
                isLoading = true
            }
        }
        .plozzSheet(item: $throughputItem) { item in
            GuangyaThroughputView(title: item.title) {
                guard mayPlay else { throw CancellationError() }
                let playback = try await provider.playbackInfo(for: item.id)
                guard mayPlay, case .authenticatedHTTP(let locator) = playback.playbackSource else {
                    throw CancellationError()
                }
                let resource = try await appModel.authenticatedHTTPResolver.resolveForPlayback(locator)
                guard mayPlay else { throw CancellationError() }
                return try await HTTPRangeThroughputProbe.compare(resource)
            }
        }
        .plozziOSPlayerCover(item: $playback, orientation: appModel.settings.playback.settings.orientation,
                             versionSelectionMode: appModel.settings.playback.settings.versionSelectionMode) { request, orientation in
            if mayPlay {
                PlozziOSPlayerView(request: request, provider: provider, orientation: orientation)
            }
        }
    }

    private var selectionActions: some View {
        SettingsSectionGroup {
            if selection.isSelecting {
                Button {
                    openLibraryTypes(for: selection.folders)
                } label: {
                    HStack {
                        Label("Add", systemImage: "folder.badge.plus")
                        Spacer()
                        Text(selection.folders.count.formatted())
                    }
                }
                .settingsActionRow()
                .disabled(selection.folders.isEmpty || selection.isUpdating)
                Button("Cancel", systemImage: "xmark") { selection.clear() }
                    .settingsActionRow()
                    .disabled(selection.isUpdating)
            } else {
                if !isRoot {
                    Button {
                        openLibraryTypes(for: [.init(
                            id: route.containerID, title: title, ancestors: ancestors, parentTitle: parentTitle
                        )])
                    } label: {
                        Label("Use This Folder", systemImage: "folder.badge.plus")
                    }
                    .settingsActionRow()
                    .disabled(selection.isUpdating)
                }
                Button("Select", systemImage: "checklist") { selection.isSelecting = true }
                    .settingsActionRow()
                    .disabled(selection.isUpdating)
            }
            if selection.isUpdating { ProgressView() }
            if let libraryError { InlineErrorMessage(Text(verbatim: libraryError)) }
        }
    }

    @ViewBuilder
    private func mountedLibraryRow(_ mount: GuangyaLibraryMount) -> some View {
        let accountID = provider.rootLibrary.sourceAccountID ?? ""
        let library = mount.library(accountID: accountID)
        let label = Label { Text(verbatim: library.title) } icon: { Image(systemName: "rectangle.stack") }
        if mayPlay {
            GuangyaMountScanStatus(provider: provider, mount: mount, status: appModel.shareScanStatus) {
                HStack(spacing: 0) {
                    SettingsPageLink {
                        PlozziOSLibraryDestinationView(
                            appModel: appModel, route: .init(library: library, accountID: accountID)
                        )
                    } label: { label }
                    .settingsActionRow()
                    if mayManage {
                        Menu {
                            Button("Scan Now", systemImage: "arrow.clockwise") {
                                updateLibrary {
                                    try await appModel.rescanGuangyaLibrary(
                                        mount, provider: provider, generation: selection.generation
                                    )
                                }
                            }
                            Button("Remove", systemImage: "trash", role: .destructive) {
                                mountToRemove = mount
                                showsRemoval = true
                            }
                        } label: {
                            Image(systemName: "ellipsis.circle")
                                .frame(width: 44, height: 44)
                        }
                        .accessibilityLabel(Text("More"))
                        .padding(.trailing, 6)
                        .disabled(selection.isUpdating)
                    }
                }
            }
        } else {
            label.settingsPreviewRow()
        }
    }

    @ViewBuilder
    private func folderEntry(_ item: MediaItem) -> some View {
        if item.kind == .folder {
            let folder = GuangyaFolderSelection.Folder(
                id: item.id, title: item.title, ancestors: ancestors + [route.containerID], parentTitle: isRoot ? nil : title
            )
            HStack(spacing: 0) {
                // The link owns this push in the same stack as Browse Files.
                // It doesn't depend on a value destination registered on the pushed root.
                SettingsPageLink {
                    let library = MediaLibrary(id: folder.id, title: folder.title, kind: .folder)
                    GuangyaFolderView(
                        appModel: appModel, provider: provider,
                        route: .init(library: library, accountID: item.sourceAccountID), title: folder.title,
                        selection: selection, ancestors: folder.ancestors, parentTitle: folder.parentTitle
                    )
                } label: {
                    Label { Text(verbatim: folder.title) } icon: { Image(systemName: "folder") }
                }
                .settingsActionRow()
                .accessibilityIdentifier("guangya-folder-" + folder.id)
                if selection.isSelecting && mayManage {
                    let covered = selection.includesAncestor(of: folder)
                    let selected = selection.contains(folder.id) || covered
                    Button { selection.toggle(folder) } label: {
                        Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                            .frame(width: 44, height: 44)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(Text(verbatim: folder.title))
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .disabled(covered || selection.isUpdating)
                    .padding(.trailing, 6)
                }
            }
        } else if mayPlay && !selection.isSelecting {
            Button {
                guard mayPlay else { return }
                playback = PlozziOSPlaybackRequest(resolvedLinkItem: item, usesRecentSourcePosition: true)
            } label: {
                Label { Text(verbatim: item.title) } icon: { Image(systemName: "play.rectangle") }
            }
            .settingsActionRow()
            .contextMenu {
                Button {
                    guard mayPlay, playback == nil else { return }
                    throughputItem = item
                } label: {
                    Label {
                        Text(verbatim: locale.language.languageCode?.identifier == "zh" ? "测试原文件下载" : "Test Original Download")
                    } icon: { Image(systemName: "speedometer") }
                }
            }
        } else {
            Label { Text(verbatim: item.title) } icon: { Image(systemName: "play.rectangle") }
                .settingsPreviewRow()
        }
    }

    @ViewBuilder
    private var directoryStatus: some View {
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

    private func openLibraryTypes(for folders: [GuangyaFolderSelection.Folder]) {
        foldersToMount = folders
        showsLibraryTypes = true
    }

    private func chooseLibrary(_ content: GuangyaLibraryMount.Content) {
        let mounts = foldersToMount.map {
            GuangyaLibraryMount(folderID: $0.id, title: $0.title, content: content, parentTitle: $0.parentTitle)
        }
        updateLibrary {
            try await appModel.configureGuangyaLibraries(
                mounts, provider: provider, generation: selection.generation, selectionID: selection.librarySelectionID
            )
            selection.clear()
        }
    }

    private func updateLibrary(_ action: @escaping @MainActor () async throws -> Void) {
        guard mayManage, !selection.isUpdating else { return }
        selection.isUpdating = true
        libraryError = nil
        Task { @MainActor in
            defer { selection.isUpdating = false }
            do { try await action() }
            catch is CancellationError { return }
            catch {
                if sourceIsCurrent { libraryError = error.localizedDescription }
            }
        }
    }

    private struct Fetch: Hashable {
        let allowed: Bool
        let page: Int
        let reload: Int
    }

    private func readPage(_ request: Fetch) async {
        guard request.allowed else { return }
        isLoading = true
        errorText = nil
        do {
            let response = try await provider.folder(route.containerID, page: request.page)
            try Task.checkCancellation()
            guard fetch == request else { return }
            if request.page == 0 { items = [] }
            var seen = Set(items.map(\.id))
            items += response.items.filter { ($0.kind == .folder || $0.kind == .movie) && seen.insert($0.id).inserted }
            hasMore = response.hasMore
            isLoading = false
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, fetch == request else { return }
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

private struct GuangyaMountScanStatus<Content: View>: View {
    let provider: GuangyaProvider
    let mount: GuangyaLibraryMount
    let status: ShareScanStatusModel
    @ViewBuilder let content: () -> Content
    @Environment(\.locale) private var locale
    @State private var counts: (discovered: Int, indexed: Int, unindexed: Int)?
    @State private var didReadCounts = false

    var body: some View {
        if let accountID = provider.rootLibrary.sourceAccountID {
            let id = mount.catalogKey(accountID: accountID)
            let state = status.state(forShareID: id)
            VStack(spacing: 0) {
                content()
                if state?.isBusy == true {
                    ShareScanProgressBanner(status: status, shareID: id)
                } else if let counts {
                    let isChinese = locale.language.languageCode?.identifier == "zh"
                    Text(verbatim: isChinese
                         ? "发现 \(counts.discovered) 个视频，已入库 \(counts.indexed) 个，未入库 \(counts.unindexed) 个"
                         : "\(counts.discovered) videos found, \(counts.indexed) indexed, \(counts.unindexed) unindexed")
                        .font(.footnote)
                        .plozzForeground(.secondary)
                        .settingsPreviewRow()
                } else if didReadCounts && state?.lastScanAt != nil {
                    Text(verbatim: locale.language.languageCode?.identifier == "zh"
                         ? "未取得完整扫描结果。可从本行菜单重新扫描。"
                         : "The scan was incomplete. You can scan again from this row’s menu.")
                        .font(.footnote)
                        .plozzForeground(.secondary)
                        .settingsPreviewRow()
                }
            }
            .task(id: ScanState(isScanning: state?.isScanning == true, lastScan: state?.lastScanAt)) {
                counts = nil
                didReadCounts = false
                guard state?.isScanning != true else { return }
                do {
                    let snapshot = try await provider.completedScanCounts(mount)
                    guard !Task.isCancelled else { return }
                    counts = snapshot
                    didReadCounts = true
                } catch {
                    // The scan or source can disappear while the storage is opening.
                }
            }
        }
    }

    private struct ScanState: Equatable {
        let isScanning: Bool
        let lastScan: Date?
    }
}
#endif
