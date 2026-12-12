import AppKit
import CoreImage
import QuarkFSCore
import SwiftUI

@MainActor
final class QRLoginViewModel: ObservableObject {
    @Published var scanURL: URL?
    @Published var statusText = "正在生成登录二维码…"
    @Published var isWorking = true
    @Published var errorText: String?

    private var task: Task<Void, Never>?
    private var attempt = UUID()

    func start(onSuccess: @escaping (String) async -> Bool) {
        task?.cancel()
        attempt = UUID()
        let currentAttempt = attempt
        scanURL = nil
        errorText = nil
        isWorking = true
        statusText = "正在生成登录二维码…"
        task = Task {
            let client = QuarkLoginClient()
            do {
                let login = try await client.start()
                try Task.checkCancellation()
                scanURL = login.scanURL
                statusText = "请使用夸克 App 扫码并在手机上确认"

                let deadline = Date().addingTimeInterval(120)
                while !Task.isCancelled, Date() < deadline {
                    let result = try await client.poll(login)
                    try Task.checkCancellation()
                    switch result {
                    case .waitingForScan:
                        statusText = "等待扫码…"
                    case .waitingForConfirmation:
                        statusText = "已扫码，请在手机上确认登录"
                    case .authorized(let ticket):
                        statusText = "正在完成登录…"
                        let cookie = try await client.finish(serviceTicket: ticket)
                        try Task.checkCancellation()
                        statusText = "正在保存登录信息…"
                        let saved = await onSuccess(cookie)
                        guard !Task.isCancelled, currentAttempt == attempt else { return }
                        isWorking = false
                        if !saved {
                            // The QR code is spent; offer a new one with the reason.
                            scanURL = nil
                            errorText = "登录信息未能保存，请按主窗口提示处理后重新生成二维码"
                            statusText = "登录未完成"
                        }
                        return
                    }
                    try await Task.sleep(for: .seconds(1))
                }
                throw CocoaError(.userCancelled, userInfo: [
                    NSLocalizedDescriptionKey: "二维码已过期，请重试"
                ])
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, currentAttempt == attempt else { return }
                isWorking = false
                scanURL = nil
                errorText = error.localizedDescription
                statusText = "登录未完成"
            }
        }
    }

    func cancel() {
        task?.cancel()
    }
}

struct QRLoginView: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var model = QRLoginViewModel()
    /// Saves the cookie; returns false when it could not be saved.
    let onSuccess: (String) async -> Bool

    var body: some View {
        VStack(spacing: 16) {
            VStack(spacing: 6) {
                Text("登录夸克网盘").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                Text("使用夸克 App 扫码，在手机上确认登录。")
                    .font(.callout).foregroundStyle(.secondary)
            }

            Group {
                if let url = model.scanURL, let image = QRCodeGenerator.image(for: url.absoluteString) {
                    Image(nsImage: image)
                        .interpolation(.none)
                        .resizable()
                        .frame(width: 230, height: 230)
                        .padding(12)
                        .background(.white, in: RoundedRectangle(cornerRadius: 16))
                        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(.quaternary))
                        .accessibilityLabel("夸克登录二维码")
                } else if model.isWorking {
                    ProgressView()
                        .accessibilityLabel("正在生成二维码")
                        .controlSize(.large)
                        .frame(width: 254, height: 254)
                }
            }

            Text(model.statusText)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)

            if let error = model.errorText {
                ScrollView {
                    Text(verbatim: error)
                        .foregroundStyle(.red).font(.callout)
                        .textSelection(.enabled).multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity)
                }
                .frame(maxHeight: 160)
                Button("重新生成") {
                    model.isWorking = true
                    model.errorText = nil
                    model.start(onSuccess: onSuccess)
                }
            }

            Divider()
            HStack {
                Label("登录信息保存在钥匙串中", systemImage: "lock")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(28)
        .frame(width: 370)
        .onAppear { model.start(onSuccess: onSuccess) }
        .onDisappear { model.cancel() }
    }
}

private enum QRCodeGenerator {
    static func image(for string: String) -> NSImage? {
        guard let data = string.data(using: .utf8),
              let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(data, forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 10, y: 10))
        let context = CIContext()
        guard let cgImage = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        return NSImage(cgImage: cgImage, size: NSSize(width: 230, height: 230))
    }
}
