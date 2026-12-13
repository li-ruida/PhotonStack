// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "PhotonStack",
    platforms: [
        .macOS(.v14),
        .iOS(.v17),
    ],
    products: [
        .library(name: "PhotonStackAppCore", targets: ["PhotonStackAppCore"]),
        .library(name: "PhotonStackEngineBridge", targets: ["PhotonStackEngineBridge"]),
        .library(name: "PhotonStackProcessing", targets: ["PhotonStackProcessing"]),
        .library(name: "PhotonStackUI", targets: ["PhotonStackUI"]),
        .executable(name: "PhotonStackMac", targets: ["PhotonStackMac"]),
        .executable(name: "PhotonStackQualityQA", targets: ["PhotonStackQualityQA"]),
    ],
    targets: [
        .target(
            name: "PhotonStackAppCore",
            path: "packages/PhotonStackAppCore/Sources"
        ),
        .testTarget(
            name: "PhotonStackAppCoreTests",
            dependencies: ["PhotonStackAppCore"],
            path: "packages/PhotonStackAppCore/Tests"
        ),
        .target(
            name: "PhotonStackEngineBridge",
            path: "engine",
            sources: [
                "src/AstroDevelop.cpp",
                "src/AstrometricValidation.cpp",
                "src/SkyAnnotation.cpp",
                "src/SpectralCalibration.cpp",
                "src/SpectralCalibrator.cpp",
                "src/StellarPhotometry.cpp",
                "src/FitsNumericTable.cpp",
                "src/MasterRegistration.cpp",
                "src/LinearMatch.cpp",
                "src/PsfMeasurement.cpp",
                "src/MeasuredDeconvolution.cpp",
                "src/GeneralizedStretch.cpp",
                "src/ChannelComposer.cpp",
                "src/ChannelAlignment.cpp",
                "src/ArtifactTrailRemover.cpp",
                "src/ChromaticBeaconDetector.cpp",
                "src/BackgroundExtractor.cpp",
                "src/BackgroundDenoiser.cpp",
                "src/BackgroundPolynomial.cpp",
                "src/BackgroundSamples.cpp",
                "src/BackgroundRBF.cpp",
                "src/Calibrator.cpp",
                "src/CfaCalibration.cpp",
                "src/CfaDrizzle.cpp",
                "src/DeepSkyDrizzle.cpp",
                "src/CloudRemoval.cpp",
                "src/ComaReducer.cpp",
                "src/ColorAdjuster.cpp",
                "src/Curves.cpp",
                "src/DemosaicMenon.cpp",
                "src/DemosaicRatio.cpp",
                "src/DemosaicStarGuard.cpp",
                "src/DisplayGridReducer.cpp",
                "src/Deconvolution.cpp",
                "src/DrizzleStacker.cpp",
                "src/SerSequence.cpp",
                "src/FitsCodec.cpp",
                "src/CalibrationMetadata.cpp",
                "src/SensorMasterBuilder.cpp",
                "src/SensorCalibration.cpp",
                "src/SensorQuality.cpp",
                "src/FileDigest.cpp",
                "src/SensorPatternBuilder.cpp",
                "src/FrameQualityAnalyzer.cpp",
                "src/SequenceQualityAnalyzer.cpp",
                "src/DeepSkyWorkflow.cpp",
                "src/DeepSkyAnalysisCache.cpp",
                "src/DeepSkyRecipe.cpp",
                "src/FrameNormalizer.cpp",
                "src/FrequencyCoadd.cpp",
                "src/Histogram.cpp",
                "src/ImageCodec.cpp",
                "src/ImageInspector.cpp",
                "src/ImageResizer.cpp",
                "src/LocalContrast.cpp",
                "src/ReconstructionProtection.cpp",
                "src/RawCodec.cpp",
                "src/Registration.cpp",
                "src/ScientificDisplayBridge.cpp",
                "src/StageProfile.cpp",
                "src/WorkerPool.cpp",
                "src/Storage/FrameTileReader.cpp",
                "src/Storage/PackedFrame.cpp",
                "src/Stacker.cpp",
                "src/StarDetector.cpp",
                "src/StarCentroid.cpp",
                "src/StarColorCalibrator.cpp",
                "src/StarColorCleanup.cpp",
                "src/StarMask.cpp",
                "src/StarReducer.cpp",
                "src/Stretch.cpp",
                "src/MasterFrameBuilder.cpp",
                "src/MeteorLayerComposer.cpp",
                "src/MosaicBuilder.cpp",
                "src/MosaicDiagnostics.cpp",
                "src/SkyProjection.cpp",
                "src/NoiseReducer.cpp",
                "src/NonlocalDenoiser.cpp",
                "src/MultiscaleDenoiser.cpp",
                "src/PhotonStackBridge.cpp",
                "src/Sharpen.cpp",
                "src/PsfHomogenizer.cpp",
                "src/TileProcessor.cpp",
                "src/AppleRawDecoder.mm",
                "src/MetalCompute.mm",
            ],
            publicHeadersPath: "bridge/include",
            cSettings: [
                .headerSearchPath("include"),
            ],
            cxxSettings: [
                .headerSearchPath("include"),
            ],
            linkerSettings: [
                .linkedFramework("Accelerate"),
                .linkedFramework("CoreFoundation"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("CoreImage"),
                .linkedFramework("Foundation"),
                .linkedFramework("ImageIO"),
                .linkedFramework("Metal"),
            ]
        ),
        .target(
            name: "PhotonStackProcessing",
            dependencies: [
                "PhotonStackAppCore",
                "PhotonStackEngineBridge",
            ],
            path: "packages/PhotonStackProcessing/Sources"
        ),
        .testTarget(
            name: "PhotonStackProcessingTests",
            dependencies: ["PhotonStackProcessing"],
            path: "packages/PhotonStackProcessing/Tests"
        ),
        .target(
            name: "PhotonStackUI",
            dependencies: [
                "PhotonStackAppCore",
                "PhotonStackProcessing",
            ],
            path: "packages/PhotonStackUI/Sources"
        ),
        .testTarget(
            name: "PhotonStackUITests",
            dependencies: ["PhotonStackUI"],
            path: "packages/PhotonStackUI/Tests"
        ),
        .executableTarget(
            name: "PhotonStackQualityQA",
            dependencies: ["PhotonStackAppCore", "PhotonStackProcessing", "PhotonStackUI"],
            path: "tools/PhotonStackQualityQA",
            exclude: ["Info.plist"]
        ),
        .executableTarget(
            name: "PhotonStackMac",
            dependencies: [
                "PhotonStackAppCore",
                "PhotonStackProcessing",
                "PhotonStackUI",
            ],
            path: "apps/PhotonStackMac/Sources"
        ),
    ],
    cxxLanguageStandard: .cxx20
)
