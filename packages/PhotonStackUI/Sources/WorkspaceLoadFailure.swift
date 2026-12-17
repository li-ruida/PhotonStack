import PhotonStackAppCore
import SwiftUI

extension PhotonStackWorkspaceModel {
    /// A failed generated preview or a missing comparison reference must
    /// never offer to replace a different asset in the project.
    func missingOriginal(for displayed: URL?) -> PhotonStackAsset? {
        guard let displayed, let asset = selectedAsset,
              displayed.standardizedFileURL == asset.originalURL.standardizedFileURL,
              isShowingSelectedOriginal, isAssetMissing(asset) else { return nil }
        return asset
    }

    var incompleteExportURL: URL? {
        guard let job = latestJob, job.title == "Export Image", job.status == .succeeded,
              errorMessage?.hasPrefix(localized(.exportSidecarFailed)) == true else { return nil }
        return job.outputURL
    }
}

struct WorkspaceLoadFailure: View {
    @ObservedObject var model: PhotonStackWorkspaceModel
    let input: URL?
    let reason: String
    let retryIdentifier: String
    let retry: () -> Void

    var body: some View {
        let zh = model.language == .simplifiedChinese
        let missing = model.missingOriginal(for: input)
        VStack(spacing: 10) {
            Label(zh ? "无法读取图像" : "Unable to load image", systemImage: "exclamationmark.triangle")
                .font(.headline)
            if let missing {
                Text(zh ? "找不到原片。请连接原来的磁盘后重试，或重新链接到移动后的原片。"
                     : "The original is missing. Reconnect its drive and retry, or relink the file at its new location.")
                Text(missing.originalURL.path).font(.caption).lineLimit(3).truncationMode(.middle)
                    .foregroundStyle(.secondary).textSelection(.enabled)
                Button(zh ? "重新链接原片…" : "Relink original…") {
                    guard let current = model.missingOriginal(for: input), current.id == missing.id else { return }
                    presentRelinkPanel(for: current, model: model)
                }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("workspace.image.relink")
                .disabled(!model.canModifyProcessingConfiguration)
            } else {
                Text(reason).textSelection(.enabled)
            }
            Button(zh ? "重试" : "Retry", action: retry)
                .accessibilityIdentifier(retryIdentifier)
        }
        .font(.callout).multilineTextAlignment(.center)
        .frame(maxWidth: 380).padding()
        .background(PhotonStackTheme.raised, in: RoundedRectangle(cornerRadius: 8))
        .environment(\.colorScheme, .dark)
    }
}
