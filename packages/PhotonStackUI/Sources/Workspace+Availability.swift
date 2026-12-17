import Foundation
import PhotonStackAppCore

extension PhotonStackWorkspaceModel {
    func invalidateAssetAvailability() {
        availabilityGeneration &+= 1
        availabilityTask?.cancel()
        availabilityTask = nil
        availabilityDate = nil
        allAssetsOnline = nil
        scheduleAssetAvailability()
    }

    func scheduleAssetAvailability() {
        guard project.assets.count >= 32, availabilityTask == nil else { return }
        let assets = project.assets
        let generation = availabilityGeneration
        availabilityTask = Task { @MainActor [weak self] in
            let scan = Task.detached(priority: .utility) {
                for asset in assets {
                    guard !Task.isCancelled, FileVersionStamp(asset.originalURL.path) != nil else { return false }
                }
                return true
            }
            let online = await withTaskCancellationHandler { await scan.value } onCancel: { scan.cancel() }
            guard !Task.isCancelled, let self, self.availabilityGeneration == generation else { return }
            self.availabilityTask = nil
            self.availabilityDate = .now
            if self.allAssetsOnline != online {
                self.objectWillChange.send()
                self.allAssetsOnline = online
            }
        }
    }
}
