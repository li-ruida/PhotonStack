import Foundation
import Observation
import PhotonStackAppCore

@Observable @MainActor
final class WorkspaceLibraryStore {
    var selectedAssetID: PhotonStackAsset.ID?
    var pendingAssetImportCount = 0
    var batchRegistrationSelection: Set<PhotonStackAsset.ID> = []

    @ObservationIgnored var groups: SidebarAssetGroups?
    @ObservationIgnored private var assetOffsets: [UUID: Int]?
    @ObservationIgnored private var assetsByRole: [CalibrationFrameRole: [PhotonStackAsset]]?
    @ObservationIgnored private var cachedBatchAssets: [PhotonStackAsset]?
    @ObservationIgnored private var cachedMosaicAssets: [PhotonStackAsset]?

    func invalidateAssets() {
        assetOffsets = nil
        assetsByRole = nil
        cachedBatchAssets = nil
    }

    func invalidatePanels() {
        groups = nil
        cachedMosaicAssets = nil
    }

    func asset(withID id: UUID, in project: PhotonStackProject) -> PhotonStackAsset? {
        if assetOffsets == nil {
            var offsets = [UUID: Int](minimumCapacity: project.assets.count)
            for (index, asset) in project.assets.enumerated() where offsets[asset.id] == nil {
                offsets[asset.id] = index
            }
            assetOffsets = offsets
        }
        guard let index = assetOffsets?[id] else { return nil }
        return project.assets[index]
    }

    func assets(with role: CalibrationFrameRole, in project: PhotonStackProject) -> [PhotonStackAsset] {
        if assetsByRole == nil {
            assetsByRole = Dictionary(grouping: project.assets, by: \.role)
        }
        return assetsByRole?[role] ?? []
    }

    static func batchRegistrationAssets(in project: PhotonStackProject) -> [PhotonStackAsset] {
        let supportedKinds: Set<AssetKind> = [.raw, .fits, .tiff, .jpeg, .heif, .png]
        let lights = project.assets.filter { $0.role == .light }
        let sourceAssets = lights.isEmpty ? project.assets : lights
        return sourceAssets.filter { supportedKinds.contains($0.kind) }
    }

    func batchAssets(in project: PhotonStackProject) -> [PhotonStackAsset] {
        if let cachedBatchAssets { return cachedBatchAssets }
        let assets = Self.batchRegistrationAssets(in: project)
        cachedBatchAssets = assets
        return assets
    }

    func panels(in project: PhotonStackProject, mosaic: Bool) -> [PhotonStackAsset] {
        if let cachedMosaicAssets { return cachedMosaicAssets }
        let panelIDs = Set(project.mosaicPanelOrder)
        let panels = project.assets.filter {
            $0.role == .mosaic || (mosaic && $0.role == .light && panelIDs.contains($0.id))
        }
        var orderIndex: [PhotonStackAsset.ID: Int] = [:]
        for (offset, assetID) in project.mosaicPanelOrder.enumerated()
            where orderIndex[assetID] == nil {
            orderIndex[assetID] = offset
        }
        let ordered = panels.enumerated().sorted { left, right in
            let leftOrder = orderIndex[left.element.id] ?? Int.max
            let rightOrder = orderIndex[right.element.id] ?? Int.max
            if leftOrder == rightOrder {
                return left.offset < right.offset
            }
            return leftOrder < rightOrder
        }
        .map(\.element)
        cachedMosaicAssets = ordered
        return ordered
    }
}
