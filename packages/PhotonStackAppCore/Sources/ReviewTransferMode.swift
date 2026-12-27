/// Versioned display transfers shared by saved copies, presets and fresh previews.
public enum ReviewTransferMode: String, CaseIterable, Sendable {
    case neutral, auto, linear, structure, spectral, spcc
    case spectralStructure = "spectral-structure"

    public var requiresSpectralRecipe: Bool { self == .spectral || self == .spectralStructure || self == .spcc }
    public var emphasizesStructure: Bool { self == .structure || self == .spectralStructure }
    public var renderVersion: Int { emphasizesStructure ? 4 : 2 }
    public var displayCacheKey: String { "\(rawValue)-v\(renderVersion)" }

    public func supportsRenderVersion(_ recorded: String?) -> Bool {
        // Old display copies replay their recorded transfer, even when the
        // same FITS file now uses a newer transfer for a fresh preview.
        recorded == String(renderVersion) || (emphasizesStructure && (recorded == "2" || recorded == "3"))
    }
}
