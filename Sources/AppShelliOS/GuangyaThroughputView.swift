#if os(iOS)
import CoreNetworking
import CoreUI
import Foundation
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct GuangyaThroughputView: View {
    let title: String
    let measure: @MainActor () async throws -> HTTPRangeThroughputProbe.Comparison
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @Environment(\.scenePhase) private var scenePhase
    @State private var started = false
    @State private var result: HTTPRangeThroughputProbe.Comparison?
    @State private var failure: String?
    @State private var copied = false

    private var chinese: Bool { locale.language.languageCode?.identifier == "zh" }

    var body: some View {
        NavigationStack {
            List {
                Text(verbatim: title)
                if let result {
                    LabeledContent {
                        speed(result.receiveOnly)
                    } label: {
                        Text(verbatim: chinese ? "只接收" : "Receive Only")
                    }
                    LabeledContent {
                        speed(result.receiveAndWrite)
                    } label: {
                        Text(verbatim: chinese ? "接收并写盘" : "Receive and Write")
                    }
                    Button {
                        UIPasteboard.general.setItems(
                            [[UTType.plainText.identifier: result.report]], options: [.localOnly: true]
                        )
                        copied = true
                    } label: {
                        Label {
                            Text(verbatim: copied ? (chinese ? "已复制" : "Copied")
                                 : (chinese ? "复制测速结果" : "Copy Speed Test Result"))
                        } icon: {
                            Image(systemName: copied ? "checkmark" : "doc.on.doc")
                        }
                    }
                } else if let failure {
                    Text(verbatim: failure)
                } else {
                    ProgressView {
                        Text(verbatim: chinese ? "正在对比只接收与写盘的速度" : "Comparing receipt and staging speeds")
                    }
                }
            }
            .settingsPageSurface()
            .navigationTitle(Text(verbatim: chinese ? "原文件下载测速" : "Original Download Speed"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .task(id: scenePhase) {
            guard scenePhase == .active, !started else { return }
            started = true
            do {
                let comparison = try await measure()
                try Task.checkCancellation()
                result = comparison
            } catch is CancellationError {
                failure = chinese ? "测速已停止" : "Speed test stopped"
            } catch HTTPRangeThroughputProbe.Failure.httpStatus(let status) {
                failure = chinese ? "测速未完成，服务器返回 HTTP \(status)" : "Speed test ended with HTTP \(status)"
            } catch {
                failure = chinese ? "测速未完成，原文件读取中断" : "The original file transfer was interrupted"
            }
        }
    }

    private func speed(_ measurement: HTTPRangeThroughputProbe.Measurement) -> Text {
        let value = measurement.megabytesPerSecond.formatted(.number.precision(.fractionLength(2)))
        return Text(verbatim: "\(value) MB/s").monospacedDigit()
    }
}
#endif
