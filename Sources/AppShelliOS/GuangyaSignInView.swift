#if os(iOS)
import CoreModels
import CoreUI
import ProviderGuangya
import SwiftUI

struct GuangyaSignInView: View {
    @Environment(\.scenePhase) private var scenePhase
    @State private var signIn: GuangyaDeviceSignIn
    @State private var authorization: DeviceAuthorization?
    @State private var errorText: String?
    @State private var sceneRevision = 0
    @State private var attempt = 0
    let onAuthenticated: (UserSession) throws -> Void

    init(deviceID: String, onAuthenticated: @escaping (UserSession) throws -> Void) {
        _signIn = State(initialValue: GuangyaDeviceSignIn(deviceID: deviceID))
        self.onAuthenticated = onAuthenticated
    }

    var body: some View {
        VStack(spacing: 16) {
            if let errorText {
                InlineErrorMessage(Text(verbatim: errorText))
                Button("Try Again") { attempt += 1 }
                    .plozzPageActionButton()
            } else if let authorization {
                QRCodeView(authorization.verificationURL.absoluteString)
                    .frame(width: 224, height: 224)
                    .padding(16)
                    .background(.white, in: .rect(cornerRadius: 12))
            } else {
                ProgressView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .settingsPageSurface(horizontalInset: 20)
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
        do {
            let authorization = try await signIn.client.beginLogin()
            try Task.checkCancellation()
            self.authorization = authorization
            try await signIn.client.waitForLogin(authorization)
            try Task.checkCancellation()
            guard attempt == generation else { return }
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
#endif
