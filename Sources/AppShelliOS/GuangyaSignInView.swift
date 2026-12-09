#if os(iOS)
import CoreModels
import CoreUI
import FeatureAuth
import ProviderGuangya
import SwiftUI
import WebKit

struct GuangyaSignInView: View {
    @Environment(\.scenePhase) private var scenePhase
    @State private var signIn: GuangyaDeviceSignIn
    @State private var authorization: DeviceAuthorization?
    @State private var errorText: String?
    @State private var waitingMessage = "正在获取光鸭授权…"
    @State private var sceneRevision = 0
    @State private var attempt = 0
    let onAuthenticated: (UserSession) throws -> Void

    init(deviceID: String, onAuthenticated: @escaping (UserSession) throws -> Void) {
        _signIn = State(initialValue: GuangyaDeviceSignIn(deviceID: deviceID))
        self.onAuthenticated = onAuthenticated
    }

    var body: some View {
        ServerOnboardingPage(provider: .guangya, title: Text(verbatim: ProviderKind.guangya.displayName)) {
            if let errorText {
                InlineErrorMessage(Text(verbatim: errorText))
                Button("Try Again") { attempt += 1 }
                    .plozzPageActionButton()
            } else if let authorization {
                SettingsSectionGroup {
                    HStack(spacing: 16) {
                        BrandQRCodeView(payload: authorization.verificationURL.absoluteString, size: 120)
                        VStack(alignment: .leading, spacing: 6) {
                            Text("用另一台设备扫码，或在下方光鸭页面确认授权。")
                            Text(verbatim: waitingMessage).font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    GuangyaLoginPage(url: authorization.verificationURL)
                        .id(authorization.verificationURL)
                        .frame(height: 360)
                }
            } else {
                ProgressView { Text(verbatim: waitingMessage) }
            }
        }
        .task(id: attempt) { await authorize(attempt) }
        .onChange(of: scenePhase, initial: true) {
            sceneRevision += 1
            let active = scenePhase == .active
            let revision = sceneRevision
            Task { await signIn.client.setLoginForeground(active, revision: revision) }
        }
    }

    private func authorize(_ generation: Int) async {
        errorText = nil
        authorization = nil
        waitingMessage = "正在获取光鸭授权…"
        do {
            let authorization = try await signIn.client.beginLogin()
            try Task.checkCancellation()
            self.authorization = authorization
            waitingMessage = "等待扫码确认"
            try await signIn.client.waitForLogin(authorization) { progress in
                Task { @MainActor in
                    guard attempt == generation, self.authorization?.deviceCode == authorization.deviceCode else { return }
                    waitingMessage = progress.message
                }
            }
            try Task.checkCancellation()
            try onAuthenticated(signIn.approvedSession())
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, attempt == generation else { return }
            authorization = nil
            errorText = error.localizedDescription
        }
    }
}

private struct GuangyaLoginPage: UIViewRepresentable {
    let url: URL

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let page = WKWebView(frame: .zero, configuration: configuration)
        page.load(URLRequest(url: url))
        return page
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    static func dismantleUIView(_ uiView: WKWebView, coordinator: ()) {
        uiView.stopLoading()
    }
}
#endif
