#include "ImageCommands.hpp"
#include "CommandOutput.hpp"
#include "ImageCommandSupport.hpp"
#include "MosaicDiagnosticsJSON.hpp"
#include "photonstack/DrizzleStacker.hpp"
#include "photonstack/FitsCodec.hpp"
#include "photonstack/MosaicBuilder.hpp"
#include "photonstack/Registration.hpp"
#include "photonstack/Stacker.hpp"
#include <iostream>
#include <algorithm>
#include <cctype>
#include <cmath>

namespace photonstack::cli {

static photonstack::ImageWriteResult writeRegisteredFrame(
    const photonstack::ImageCodec& codec, const photonstack::Registration& registration,
    const photonstack::ImageBuffer& moving, const std::filesystem::path& outputPath, const std::string& mode,
    const photonstack::RegistrationResult& registrationResult,
    const photonstack::DistortionTransform& distortionTransform) {
    const auto streamed = codec.writeRows(moving, outputPath, [&](const photonstack::ImageRowConsumer& consumer) {
        if (mode == "distortion") {
            return registration.renderDistortionRows(moving, distortionTransform, consumer);
        }
        if (mode == "affine") {
            return registration.renderAffineRows(moving, registrationResult.affine, consumer);
        }
        if (mode == "similarity") {
            return registration.renderSimilarityRows(moving, registrationResult.transform, consumer);
        }
        return registration.renderTranslationRows(moving, registrationResult.translation, consumer);
    });
    if (streamed.ok || streamed.errorCode != "ImageRowWriteUnsupported") {
        return streamed;
    }

    const auto aligned = mode == "distortion"
                             ? registration.applyDistortion(moving, distortionTransform)
                             : (mode == "affine"
                                    ? registration.applyAffine(moving, registrationResult.affine)
                                    : (mode == "similarity"
                                           ? registration.applySimilarity(moving, registrationResult.transform)
                                           : registration.applyTranslation(moving, registrationResult.translation)));
    return codec.write(aligned, outputPath);
}

int registerImage(const Arguments& args) {
    std::optional<std::filesystem::path> referencePath;
    std::optional<std::filesystem::path> movingPath;
    std::optional<std::filesystem::path> outputPath;
    photonstack::RegistrationOptions options;
    std::string mode = "translation";

    for (std::size_t i = 0; i < args.size(); ++i) {
        const auto& arg = args[i];
        const Option option(args, i);
        if (arg == "--reference") {
            referencePath = option.image();
        } else if (arg == "--moving") {
            movingPath = option.image();
        } else if (arg == "--output") {
            outputPath = option.image();
        } else if (arg == "--mode") {
            mode = option.value("translation, similarity, or affine");
            if (mode != "translation" && mode != "similarity" && mode != "affine" && mode != "distortion") {
                printError("ArgumentInvalid", "--mode must be translation, similarity, affine, or distortion");
                return 1;
            }
        } else if (arg == "--match-tolerance") {
            options.matchTolerance = option.number("a positive number");
        } else if (arg == "--sigma-threshold") {
            options.starDetection.sigmaThreshold = option.number("a positive number");
        } else if (arg == "--minimum-matches") {
            options.minimumMatches = option.integer<std::size_t>();
            if (options.minimumMatches == 0) {
                printError("ArgumentInvalid", "--minimum-matches must be greater than zero");
                return 1;
            }
        } else {
            printError("ArgumentInvalid", "Unknown register argument: " + arg);
            return 1;
        }
    }

    if (!referencePath.has_value()) {
        printError("ArgumentMissing", "register requires --reference <image>");
        return 1;
    }
    if (!movingPath.has_value()) {
        printError("ArgumentMissing", "register requires --moving <image>");
        return 1;
    }
    if (!outputPath.has_value()) {
        printError("ArgumentMissing", "register requires --output <image>");
        return 1;
    }
    requireDistinctOutput(*outputPath, {referencePath, movingPath});

    const photonstack::ImageCodec codec;
    auto readOptions = scientificFitsReadOptions();
    readOptions.fits.debayer = true;
    const auto referenceRead = codec.read(*referencePath, readOptions);
    checkResult(referenceRead);
    const auto movingRead = codec.read(*movingPath, readOptions);
    checkResult(movingRead);

    const photonstack::Registration registration;
    photonstack::DistortionTransform distortionTransform;
    const auto registrationResult = mode == "distortion"
                                        ? registration.estimateDistortion(referenceRead.image, movingRead.image, distortionTransform, options)
                                        : (mode == "affine"
                                               ? registration.estimateAffine(referenceRead.image, movingRead.image, options)
                                               : (mode == "similarity"
                                                      ? registration.estimateSimilarity(referenceRead.image, movingRead.image, options)
                                                      : registration.estimateTranslation(referenceRead.image, movingRead.image, options)));
    checkResult(registrationResult);

    const auto writeResult = writeRegisteredFrame(codec, registration, movingRead.image, *outputPath, mode,
                                                  registrationResult, distortionTransform);
    checkResult(writeResult);

    std::cout << "{\n"
              << "  \"type\": \"complete\",\n"
              << "  \"command\": \"register\",\n"
              << "  \"fitsValues\": \"scientific\",\n"
              << "  \"mode\": \"" << jsonEscape(mode) << "\",\n"
              << "  \"dx\": " << registrationResult.translation.dx << ",\n"
              << "  \"dy\": " << registrationResult.translation.dy << ",\n"
              << "  \"scale\": " << registrationResult.transform.scale << ",\n"
              << "  \"rotationRadians\": " << registrationResult.transform.rotationRadians << ",\n"
              << "  \"affineA\": " << registrationResult.affine.a << ",\n"
              << "  \"affineB\": " << registrationResult.affine.b << ",\n"
              << "  \"affineC\": " << registrationResult.affine.c << ",\n"
              << "  \"affineD\": " << registrationResult.affine.d << ",\n"
              << "  \"matches\": " << registrationResult.matches << ",\n"
              << "  \"detectedReferenceStars\": " << registrationResult.detectedReferenceStars << ",\n"
              << "  \"detectedMovingStars\": " << registrationResult.detectedMovingStars << ",\n"
              << "  \"inlierRatio\": " << registrationResult.inlierRatio << ",\n"
              << "  \"usedFallback\": " << (registrationResult.usedFallback ? "true" : "false") << ",\n"
              << "  \"distortionValidationStars\": " << registrationResult.distortionValidation.stars << ",\n"
              << "  \"distortionEdgeErrorP90\": " << registrationResult.distortionValidation.edgeP90 << ",\n"
              << "  \"distortionEdgePatchAgreement\": " << registrationResult.distortionValidation.edgePatchAgreement << ",\n"
              << "  \"message\": \"" << jsonEscape(registrationResult.message) << "\",\n"
              << "  \"output\": \"" << jsonEscape(outputPath->string()) << "\"\n"
              << "}\n";
    return 0;
}

int buildMosaic(const Arguments& args) {
    std::optional<std::filesystem::path> outputPath;
    photonstack::MosaicOptions options;
    bool explicitAlignment = false;
    std::vector<std::filesystem::path> inputFiles;

    for (std::size_t i = 0; i < args.size(); ++i) {
        const auto& arg = args[i];
        const Option option(args, i);
        if (arg == "--output") {
            outputPath = option.image();
        } else if (arg == "--overlap-pixels") {
            options.overlapPixels = option.integer("a non-negative integer");
        } else if (arg == "--projection") {
            const auto projection = option.value("planar, cylindrical or cylindrical-precise");
            if (projection == "planar") {
                options.projection = photonstack::MosaicProjection::Planar;
            } else if (projection == "cylindrical") {
                options.projection = photonstack::MosaicProjection::Cylindrical;
            } else if (projection == "cylindrical-precise") {
                options.projection = photonstack::MosaicProjection::CylindricalPrecise;
            } else {
                printError("ArgumentInvalid", "--projection must be planar, cylindrical or cylindrical-precise");
                return 1;
            }
        } else if (arg == "--layout") {
            const auto layout = option.value("horizontal or grid");
            if (layout == "horizontal") {
                options.layout = photonstack::MosaicLayout::Horizontal;
            } else if (layout == "grid") {
                options.layout = photonstack::MosaicLayout::Grid;
            } else {
                printError("ArgumentInvalid", "--layout must be horizontal or grid");
                return 1;
            }
        } else if (arg == "--columns") {
            if (i + 1 >= args.size()) {
                printError("ArgumentMissing", "--columns requires a positive integer");
                return 1;
            }
            try {
                options.columns = parseUnsignedInteger<std::uint32_t>(args[++i]);
                if (options.columns == 0) throw std::invalid_argument("Expected a positive integer");
            } catch (const std::exception&) {
                printError("ArgumentInvalid", "--columns must be a positive integer");
                return 1;
            }
        } else if (arg == "--alignment") {
            if (i + 1 >= args.size()) {
                printError("ArgumentMissing", "--alignment requires manual, auto or wcs");
                return 1;
            }
            explicitAlignment = true;
            const auto alignment = args[++i];
            if (alignment == "manual") {
                options.alignment = photonstack::MosaicAlignment::Manual;
            } else if (alignment == "wcs") {
                options.alignment = photonstack::MosaicAlignment::Wcs;
            } else if (alignment == "auto") {
                options.alignment = photonstack::MosaicAlignment::Auto;
            } else {
                printError("ArgumentInvalid", "--alignment must be manual, auto or wcs");
                return 1;
            }
        } else if (arg == "--blend") {
            const auto blend = option.value("average, feather, or multiband");
            if (blend == "average") {
                options.blendMode = photonstack::MosaicBlendMode::Average;
            } else if (blend == "feather") {
                options.blendMode = photonstack::MosaicBlendMode::Feather;
            } else if (blend == "multiband") {
                options.blendMode = photonstack::MosaicBlendMode::Multiband;
            } else {
                printError("ArgumentInvalid", "--blend must be average, feather, or multiband");
                return 1;
            }
        } else if (arg == "--background-match") {
            if (i + 1 >= args.size() || (args[i + 1] != "constant" && args[i + 1] != "adaptive")) {
                printError("ArgumentInvalid", "--background-match requires constant or adaptive");
                return 1;
            }
            options.adaptiveBackground = args[++i] == "adaptive";
        } else if (arg == "--seam-diagnostics") {
            if (i + 1 >= args.size() || (args[i + 1] != "on" && args[i + 1] != "off")) {
                printError("ArgumentInvalid", "--seam-diagnostics requires on or off");
                return 1;
            }
            options.seamDiagnostics = args[++i] == "on";
        } else if (arg == "--exposure-match") {
            const auto value = option.value("on or off");
            if (value == "on") {
                options.exposureMatching = true;
            } else if (value == "off") {
                options.exposureMatching = false;
            } else {
                printError("ArgumentInvalid", "--exposure-match must be on or off");
                return 1;
            }
        } else if (arg == "--preview-width") {
            options.previewWidth = option.integer("a non-negative integer (0 for full resolution)");
        } else if (arg == "--alignment-width") {
            if (i + 1 >= args.size()) {
                printError("ArgumentMissing", "--alignment-width requires a positive integer");
                return 1;
            }
            try {
                options.alignmentWidth = parseUnsignedInteger<std::uint32_t>(args[++i]);
                if (options.alignmentWidth == 0) throw std::invalid_argument("Expected a positive integer");
            } catch (const std::exception&) {
                printError("ArgumentInvalid", "--alignment-width must be a positive integer");
                return 1;
            }
        } else {
            inputFiles.emplace_back(arg);
        }
    }

    if (!outputPath.has_value()) {
        printError("ArgumentMissing", "mosaic requires --output <image>");
        return 1;
    }
    if (inputFiles.empty()) {
        printError("InputMissing", "mosaic requires at least one input image");
        return 1;
    }

    for (const auto& input : inputFiles) {
        std::error_code ec;
        if (std::filesystem::equivalent(input, *outputPath, ec)) {
            printError("OutputConflictsWithInput", "Mosaic output would overwrite an input panel");
            return 1;
        }
    }

    if (!explicitAlignment && inputFiles.size() >= 2 &&
        std::all_of(inputFiles.begin(), inputFiles.end(), photonstack::isFitsPath)) {
        options.alignment = photonstack::MosaicAlignment::Auto;
    }
    if (options.alignment == photonstack::MosaicAlignment::Auto) {
        options.registration.matchTolerance = 4.0F;
        options.registration.starDetection.sigmaThreshold = 2.0F;
    }

    std::optional<photonstack::MosaicProgressStage> lastMosaicStage;
    double lastMosaicProgress = -1.0;
    options.progress = [&](const photonstack::MosaicProgress& event) {
        const char* stage = "read";
        switch (event.stage) {
        case photonstack::MosaicProgressStage::Reading:
            stage = "read";
            break;
        case photonstack::MosaicProgressStage::Resizing:
            stage = "resize";
            break;
        case photonstack::MosaicProgressStage::Projecting:
            stage = "project";
            break;
        case photonstack::MosaicProgressStage::Aligning:
            stage = "align";
            break;
        case photonstack::MosaicProgressStage::ExposureMatching:
            stage = "exposure";
            break;
        case photonstack::MosaicProgressStage::Blending:
            stage = "blend";
            break;
        case photonstack::MosaicProgressStage::Normalizing:
            stage = "normalize";
            break;
        }
        const double mappedProgress = 0.02 + event.progress * 0.88;
        const bool stageChanged = !lastMosaicStage.has_value() || *lastMosaicStage != event.stage;
        if (!stageChanged && event.progress < 1.0 && mappedProgress - lastMosaicProgress < 0.0025) {
            return;
        }
        lastMosaicStage = event.stage;
        lastMosaicProgress = mappedProgress;
        const auto step = event.panel > 0 ? std::optional<std::size_t>(event.panel) : std::nullopt;
        const auto total = event.panel > 0 ? std::optional<std::size_t>(event.panelCount) : std::nullopt;
        printProgressEvent("mosaic", "mosaic", stage, mappedProgress, step, total);
    };

    const photonstack::MosaicBuilder builder;
    const auto result = builder.stitchHorizontal(inputFiles, options);
    checkResult(result);
    const bool writeSky = result.outputGrid && photonstack::isFitsPath(*outputPath);
    if (writeSky) {
        printProgressEvent("mosaic", "mosaic", "write", 0.91);
        checkResult(photonstack::FitsCodec().write(result.image, *outputPath, &*result.outputGrid));
    } else {
        writeWithProgress(result.image, *outputPath, "mosaic", "mosaic", false);
    }
    const auto transformModelName = [](photonstack::MosaicTransformModel model) {
        switch (model) {
        case photonstack::MosaicTransformModel::Wcs: return "wcs";
        case photonstack::MosaicTransformModel::Translation:
            return "translation";
        case photonstack::MosaicTransformModel::Similarity:
            return "similarity";
        case photonstack::MosaicTransformModel::Affine:
            return "affine";
        case photonstack::MosaicTransformModel::Manual:
        default:
            return "manual";
        }
    };

    std::cout << "{\n"
              << "  \"type\": \"complete\",\n"
              << "  \"command\": \"mosaic\",\n"
              << "  \"fitsValues\": \"scientific\",\n"
              << "  \"frames\": " << inputFiles.size() << ",\n"
              << "  \"width\": " << result.image.width << ",\n"
              << "  \"height\": " << result.image.height << ",\n"
              << "  \"autoAligned\": " << (result.usedAutoAlignment ? "true" : "false") << ",\n"
              << "  \"wcsMedianPixels\": " << (result.wcsMedian ? std::to_string(*result.wcsMedian) : "null") << ",\n"
              << "  \"wcsP95Pixels\": " << (result.wcsP95 ? std::to_string(*result.wcsP95) : "null") << ",\n"
              << "  \"matches\": " << result.matchedPairs << ",\n"
              << "  \"fallbackPanels\": " << result.fallbackPanels << ",\n"
              << "  \"exposureMatched\": " << (result.exposureMatched ? "true" : "false") << ",\n"
              << "  \"blend\": \"";
    if (result.blendMode == photonstack::MosaicBlendMode::Multiband) {
        std::cout << "multiband";
    } else {
        std::cout << (result.blendMode == photonstack::MosaicBlendMode::Feather ? "feather" : "average");
    }
    std::cout << "\",\n  \"seams\": ";
    photonstack::cli::writeMosaicSeams(std::cout, result.seams, inputFiles, jsonEscape);
    std::cout << ",\n  \"placements\": [";
    for (std::size_t i = 0; i < result.placements.size(); ++i) {
        const auto& placement = result.placements[i];
        if (i > 0) {
            std::cout << ", ";
        }
        std::cout << "{\"index\":" << i
                  << ",\"x\":" << placement.x
                  << ",\"y\":" << placement.y
                  << ",\"a\":" << placement.a
                  << ",\"b\":" << placement.b
                  << ",\"c\":" << placement.c
                  << ",\"d\":" << placement.d
                  << ",\"dx\":" << placement.dx
                  << ",\"dy\":" << placement.dy
                  << ",\"scaleX\":" << std::hypot(placement.a, placement.c)
                  << ",\"scaleY\":" << std::hypot(placement.b, placement.d)
                  << ",\"rotationDegrees\":" << std::atan2(placement.c, placement.a) * 180.0 / 3.14159265358979323846
                  << ",\"model\":\"" << transformModelName(placement.transformModel) << "\""
                  << ",\"matches\":" << placement.matches
                  << ",\"references\":" << placement.referenceCount
                  << ",\"autoAligned\":" << (placement.autoAligned ? "true" : "false")
                  << ",\"fallback\":" << (placement.usedFallback ? "true" : "false")
                  << ",\"reducedModel\":" << (placement.usedReducedModel ? "true" : "false")
                  << ",\"coarseAlignment\":" << (placement.usedCoarseAlignment ? "true" : "false")
                  << ",\"residualAxis\":\"" << (placement.residualAlongY ? "y" : "x") << "\""
                  << ",\"residuals\":[";
        for (std::size_t j = 0; j < placement.residuals.size(); ++j) {
            const auto& knot = placement.residuals[j];
            if (j > 0) std::cout << ",";
            std::cout << "[" << knot.position << "," << knot.x << "," << knot.y << "]";
        }
        if (!placement.residuals.empty() && placement.residuals.front().crossMax > 0) {
            std::cout << "],\"residualCross\":[";
            for (std::size_t j = 0; j < placement.residuals.size(); ++j) {
                const auto& k = placement.residuals[j];
                if (j) std::cout << ",";
                std::cout << "[" << k.slopeX << "," << k.slopeY << "," << k.crossMin << "," << k.crossMax << "]";
            }
        }
        std::cout << "],\"alignmentStars\":[";
        for (std::size_t j = 0; j < placement.alignmentStars.size(); ++j) {
            if (j > 0) std::cout << ",";
            const auto& star = placement.alignmentStars[j];
            std::cout << "[" << star[0] << "," << star[1] << "]";
        }
        std::cout << "]}";
    }
    std::cout << "],\n"
              << "  \"output\": \"" << jsonEscape(outputPath->string()) << "\"\n"
              << "}\n";
    return 0;
}

int registerBatch(const Arguments& args) {
    struct FrameSummary {
        bool ok = false;
        bool reference = false;
        bool usedFallback = false;
        std::size_t matches = 0;
        std::size_t detectedReferenceStars = 0;
        std::size_t detectedMovingStars = 0;
        float inlierRatio = 0.0F;
        std::string input;
        std::string output;
        std::string errorCode;
        std::string message;
    };

    std::optional<std::filesystem::path> referencePath;
    std::optional<std::filesystem::path> inputDirectory;
    std::optional<std::filesystem::path> outputDirectory;
    std::vector<std::filesystem::path> inputFiles;
    photonstack::RegistrationOptions options;
    std::string mode = "distortion";
    std::string outputFormat = "tiff";
    std::string prefix = "aligned-";
    bool includeReference = true;

    for (std::size_t i = 0; i < args.size(); ++i) {
        const auto& arg = args[i];
        const Option option(args, i);
        if (arg == "--reference") {
            referencePath = option.image();
        } else if (arg == "--input") {
            inputDirectory = option.value("a directory path");
        } else if (arg == "--output-dir") {
            outputDirectory = option.value("a directory path");
        } else if (arg == "--mode") {
            mode = option.value("translation, similarity, affine, or distortion");
            if (mode != "translation" && mode != "similarity" && mode != "affine" && mode != "distortion") {
                printError("ArgumentInvalid", "--mode must be translation, similarity, affine, or distortion");
                return 1;
            }
        } else if (arg == "--output-format") {
            outputFormat = option.value("tiff, png, or fits");
            std::transform(outputFormat.begin(), outputFormat.end(), outputFormat.begin(),
                           [](unsigned char c) { return static_cast<char>(std::tolower(c)); });
            if (outputFormat != "tiff" && outputFormat != "tif" && outputFormat != "png" &&
                outputFormat != "fits" && outputFormat != "fit" && outputFormat != "fts") {
                printError("ArgumentInvalid", "--output-format must be tiff, png, or fits");
                return 1;
            }
        } else if (arg == "--prefix") {
            prefix = option.value("a filename prefix");
        } else if (arg == "--include-reference") {
            includeReference = option.onOff();
        } else if (arg == "--match-tolerance") {
            options.matchTolerance = option.number("a positive number");
        } else if (arg == "--sigma-threshold") {
            options.starDetection.sigmaThreshold = option.number("a positive number");
        } else if (arg == "--min-peak") {
            options.starDetection.minPeak = option.number("a positive number");
        } else if (arg == "--max-stars") {
            options.starDetection.maxStars = option.integer<std::size_t>();
        } else if (arg == "--minimum-matches") {
            options.minimumMatches = option.integer<std::size_t>();
            if (options.minimumMatches == 0) {
                printError("ArgumentInvalid", "--minimum-matches must be greater than zero");
                return 1;
            }
        } else {
            inputFiles.emplace_back(arg);
        }
    }

    if (!referencePath.has_value()) {
        printError("ArgumentMissing", "register-batch requires --reference <image>");
        return 1;
    }
    if (!outputDirectory.has_value()) {
        printError("ArgumentMissing", "register-batch requires --output-dir <directory>");
        return 1;
    }
    if (inputDirectory.has_value()) {
        if (!std::filesystem::is_directory(*inputDirectory)) {
            printError("InputPathInvalid", "--input must point to a directory");
            return 1;
        }
        auto directoryInputs = collectDirectoryInputs(*inputDirectory);
        inputFiles.insert(inputFiles.end(), directoryInputs.begin(), directoryInputs.end());
    }
    if (inputFiles.empty()) {
        printError("InputMissing", "No input images were provided");
        return 1;
    }

    try {
        std::filesystem::create_directories(*outputDirectory);
    } catch (const std::exception& error) {
        printError("OutputPathInvalid", std::string("Could not create output directory: ") + error.what());
        return 1;
    }

    const bool fitsOutput = outputFormat == "fits" || outputFormat == "fit" || outputFormat == "fts";
    const auto outputExtension = outputFormat == "png" ? std::string(".png")
                                                        : (fitsOutput ? std::string(".fits") : std::string(".tiff"));
    if (fitsOutput) {
        outputFormat = "fits";
    } else if (outputFormat == "tif") {
        outputFormat = "tiff";
    }
    const auto sameFile = [](const std::filesystem::path& left, const std::filesystem::path& right) {
        try {
            return std::filesystem::equivalent(left, right);
        } catch (const std::exception&) {
            return left.lexically_normal() == right.lexically_normal();
        }
    };

    // Reserve names in write order and reject conflicts across the entire batch
    // before copying the reference or replacing any previous output.
    BatchOutputPaths outputs(*outputDirectory, prefix, outputExtension, inputFiles, referencePath);
    const auto referenceOutput = includeReference ? outputs.next(*referencePath) : std::filesystem::path{};
    std::vector<std::filesystem::path> frameOutputs;
    frameOutputs.reserve(inputFiles.size());
    for (const auto& input : inputFiles) {
        frameOutputs.push_back(sameFile(input, *referencePath) ? std::filesystem::path{} : outputs.next(input));
    }

    const photonstack::ImageCodec codec;
    auto readOptions = scientificFitsReadOptions();
    readOptions.fits.debayer = true;
    const auto referenceRead = codec.read(*referencePath, readOptions);
    checkResult(referenceRead);

    const photonstack::Registration registration;
    std::vector<FrameSummary> frames;
    std::size_t alignedFrames = 0;
    std::size_t failedFrames = 0;
    const std::size_t totalSteps = inputFiles.size() + (includeReference ? 1 : 0);
    std::size_t currentStep = 0;

    if (includeReference) {
        const auto writeResult = codec.write(referenceRead.image, referenceOutput);
        FrameSummary summary;
        summary.reference = true;
        summary.input = referencePath->string();
        summary.output = referenceOutput.string();
        summary.ok = writeResult.ok;
        summary.errorCode = writeResult.errorCode;
        summary.message = writeResult.ok ? "Reference frame copied into aligned batch" : writeResult.message;
        frames.push_back(summary);
        alignedFrames += writeResult.ok ? 1 : 0;
        failedFrames += writeResult.ok ? 0 : 1;
        ++currentStep;
        printProgressEvent("register-batch", "register-batch", "reference", static_cast<double>(currentStep) / static_cast<double>(std::max<std::size_t>(totalSteps, 1)), currentStep, totalSteps);
    }

    for (std::size_t index = 0; index < inputFiles.size(); ++index) {
        const auto& inputPath = inputFiles[index];
        const auto& outputPath = frameOutputs[index];
        if (outputPath.empty()) {
            ++currentStep;
            printProgressEvent("register-batch", "register-batch", "skip-reference",
                               static_cast<double>(currentStep) / static_cast<double>(std::max<std::size_t>(totalSteps, 1)),
                               currentStep, totalSteps);
            continue;
        }

        FrameSummary summary;
        summary.input = inputPath.string();
        summary.output = outputPath.string();

        const auto movingRead = codec.read(inputPath, readOptions);
        if (!movingRead.ok) {
            summary.errorCode = movingRead.errorCode;
            summary.message = movingRead.message;
            frames.push_back(summary);
            ++failedFrames;
            ++currentStep;
            printProgressEvent("register-batch", "register-batch", "read-failed",
                               static_cast<double>(currentStep) / static_cast<double>(std::max<std::size_t>(totalSteps, 1)),
                               currentStep, totalSteps);
            continue;
        }

        photonstack::DistortionTransform distortionTransform;
        const auto registrationResult =
            mode == "distortion"
                ? registration.estimateDistortion(referenceRead.image, movingRead.image, distortionTransform, options)
                : (mode == "affine"
                       ? registration.estimateAffine(referenceRead.image, movingRead.image, options)
                       : (mode == "similarity" ? registration.estimateSimilarity(referenceRead.image, movingRead.image, options)
                                               : registration.estimateTranslation(referenceRead.image, movingRead.image, options)));
        if (!registrationResult.ok) {
            summary.errorCode = registrationResult.errorCode;
            summary.message = registrationResult.message;
            summary.detectedReferenceStars = registrationResult.detectedReferenceStars;
            summary.detectedMovingStars = registrationResult.detectedMovingStars;
            frames.push_back(summary);
            ++failedFrames;
            ++currentStep;
            printProgressEvent("register-batch", "register-batch", "align-failed",
                               static_cast<double>(currentStep) / static_cast<double>(std::max<std::size_t>(totalSteps, 1)),
                               currentStep, totalSteps);
            continue;
        }

        const auto writeResult = writeRegisteredFrame(codec, registration, movingRead.image, outputPath, mode,
                                                      registrationResult, distortionTransform);
        summary.ok = writeResult.ok;
        summary.errorCode = writeResult.errorCode;
        summary.message = writeResult.ok ? registrationResult.message : writeResult.message;
        summary.matches = registrationResult.matches;
        summary.detectedReferenceStars = registrationResult.detectedReferenceStars;
        summary.detectedMovingStars = registrationResult.detectedMovingStars;
        summary.inlierRatio = registrationResult.inlierRatio;
        summary.usedFallback = registrationResult.usedFallback;
        frames.push_back(summary);
        alignedFrames += writeResult.ok ? 1 : 0;
        failedFrames += writeResult.ok ? 0 : 1;
        ++currentStep;
        printProgressEvent("register-batch", "register-batch", writeResult.ok ? "aligned" : "write-failed",
                           static_cast<double>(currentStep) / static_cast<double>(std::max<std::size_t>(totalSteps, 1)),
                           currentStep, totalSteps);
    }

    std::cout << "{\n"
              << "  \"type\": \"" << (failedFrames == 0 ? "complete" : "partial") << "\",\n"
              << "  \"command\": \"register-batch\",\n"
              << "  \"fitsValues\": \"scientific\",\n"
              << "  \"mode\": \"" << jsonEscape(mode) << "\",\n"
              << "  \"frames\": " << frames.size() << ",\n"
              << "  \"alignedFrames\": " << alignedFrames << ",\n"
              << "  \"failedFrames\": " << failedFrames << ",\n"
              << "  \"outputFormat\": \"" << jsonEscape(outputFormat) << "\",\n"
              << "  \"outputDirectory\": \"" << jsonEscape(outputDirectory->string()) << "\",\n"
              << "  \"items\": [\n";
    for (std::size_t index = 0; index < frames.size(); ++index) {
        const auto& frame = frames[index];
        std::cout << "    {\"ok\":" << (frame.ok ? "true" : "false")
                  << ",\"reference\":" << (frame.reference ? "true" : "false")
                  << ",\"input\":\"" << jsonEscape(frame.input) << "\""
                  << ",\"output\":\"" << jsonEscape(frame.output) << "\""
                  << ",\"matches\":" << frame.matches
                  << ",\"detectedReferenceStars\":" << frame.detectedReferenceStars
                  << ",\"detectedMovingStars\":" << frame.detectedMovingStars
                  << ",\"inlierRatio\":" << frame.inlierRatio
                  << ",\"usedFallback\":" << (frame.usedFallback ? "true" : "false")
                  << ",\"errorCode\":\"" << jsonEscape(frame.errorCode) << "\""
                  << ",\"message\":\"" << jsonEscape(frame.message) << "\"}";
        if (index + 1 < frames.size()) {
            std::cout << ",";
        }
        std::cout << "\n";
    }
    std::cout << "  ]\n"
              << "}\n";
    return failedFrames == 0 ? 0 : 1;
}

int stackImages(const Arguments& args) {
    std::optional<std::filesystem::path> inputDirectory;
    std::optional<std::filesystem::path> outputPath;
    std::string method = "average";
    photonstack::StackOptions stackOptions;
    std::vector<std::filesystem::path> inputFiles;

    for (std::size_t i = 0; i < args.size(); ++i) {
        const auto& arg = args[i];
        const Option option(args, i);
        if (arg == "--input") {
            inputDirectory = option.value("a directory path");
        } else if (arg == "--output") {
            outputPath = option.image();
        } else if (arg == "--interpolation") {
            if (i + 1 >= args.size() || (args[i + 1] != "bilinear" && args[i + 1] != "bicubic")) {
                printError("ArgumentInvalid", "--interpolation requires bilinear or bicubic");
                return 1;
            }
            stackOptions.interpolation = args[++i] == "bicubic" ? photonstack::RegistrationInterpolation::Bicubic : photonstack::RegistrationInterpolation::Bilinear;
        } else if (arg == "--refine-centroids") {
            if (i + 1 >= args.size() || (args[i + 1] != "on" && args[i + 1] != "off")) {
                printError("ArgumentInvalid", "--refine-centroids requires on or off"); return 1;
            }
            stackOptions.registration.refineSimilarityCentroids = args[++i] == "on";
        } else if (arg == "--alignment-reference") {
            if (i + 1 >= args.size() || args[i + 1].empty() || args[i + 1].starts_with("--")) {
                printError("ArgumentMissing", "--alignment-reference requires an image path");
                return 1;
            }
            stackOptions.alignmentReference = args[++i];
        } else if (arg == "--frame-weights") {
            const std::string value = option.value("comma-separated positive weights");
            stackOptions.frameWeights.clear();
            try {
                std::size_t begin = 0;
                while (true) {
                    const auto comma = value.find(',',begin);
                    const float weight = parseFiniteFloat(value.substr(begin,comma == std::string::npos ? comma : comma-begin));
                    if (weight <= 0) throw std::invalid_argument("weight");
                    stackOptions.frameWeights.push_back(weight);
                    if (comma == std::string::npos) break;
                    begin = comma+1;
                }
            } catch (...) {
                printError("ArgumentInvalid", "--frame-weights requires finite positive weights"); return 1;
            }
        } else if (arg == "--fits-cfa-gains") {
            if (!parseCfaGains(args, i, stackOptions.cfaInterpolationGains)) return 1;
        } else if (arg == "--fits-demosaic") {
            stackOptions.fitsDemosaic = fitsDemosaic(i + 1 < args.size() ? args[++i] : "");
        } else if (arg == "--fits-debayer" || arg == "--normalize-background") {
            if (i + 1 >= args.size() || (args[i + 1] != "on" && args[i + 1] != "off")) {
                printError("ArgumentInvalid", arg + " requires on or off");
                return 1;
            }
            const bool enabled = args[++i] == "on";
            if (arg == "--fits-debayer")
                stackOptions.debayerFits = enabled;
            else
                stackOptions.normalizeBackground = enabled;
        } else if (arg == "--method") {
            method = option.value();
        } else if (arg == "--sigma-low") {
            stackOptions.sigma.sigmaLow = option.number("a positive number");
        } else if (arg == "--sigma-high") {
            stackOptions.sigma.sigmaHigh = option.number("a positive number");
        } else if (arg == "--percentile-low") {
            stackOptions.percentile.low = option.number("a number between 0 and 1");
        } else if (arg == "--percentile-high") {
            stackOptions.percentile.high = option.number("a number between 0 and 1");
        } else if (arg == "--align") {
            const auto alignMode = option.value();
            if (alignMode == "translation") {
                stackOptions.alignTranslation = true;
                stackOptions.alignSimilarity = false;
                stackOptions.alignAffine = false;
                stackOptions.alignDistortion = false;
            } else if (alignMode == "similarity") {
                stackOptions.alignSimilarity = true;
                stackOptions.alignTranslation = false;
                stackOptions.alignAffine = false;
                stackOptions.alignDistortion = false;
            } else if (alignMode == "affine") {
                stackOptions.alignAffine = true;
                stackOptions.alignSimilarity = false;
                stackOptions.alignTranslation = false;
                stackOptions.alignDistortion = false;
            } else if (alignMode == "distortion") {
                stackOptions.alignDistortion = true;
                stackOptions.alignAffine = false;
                stackOptions.alignSimilarity = false;
                stackOptions.alignTranslation = false;
            } else {
                printError("ArgumentInvalid", "--align must be translation, similarity, affine, or distortion");
                return 1;
            }
        } else if (arg == "--match-tolerance") {
            stackOptions.registration.matchTolerance = option.number("a positive number");
        } else if (arg == "--sigma-threshold") {
            stackOptions.registration.starDetection.sigmaThreshold = option.number("a positive number");
        } else if (arg == "--minimum-matches") {
            stackOptions.registration.minimumMatches = option.integer<std::size_t>();
            if (stackOptions.registration.minimumMatches == 0) {
                printError("ArgumentInvalid", "--minimum-matches must be greater than zero");
                return 1;
            }
        } else {
            inputFiles.emplace_back(arg);
        }
    }

    if (!outputPath.has_value()) {
        printError("ArgumentMissing", "stack requires --output <image>");
        return 1;
    }
    if (method != "average" && method != "weighted" && method != "median" && method != "sigma" &&
        method != "winsorized" && method != "percentile" && method != "maximum" && method != "minimum") {
        printError("MethodUnsupported",
                   "Supported stack methods are average, weighted, median, sigma, winsorized, percentile, maximum, and minimum");
        return 1;
    }

    if (inputDirectory.has_value()) {
        if (!std::filesystem::is_directory(*inputDirectory)) {
            printError("InputPathInvalid", "--input must point to a directory");
            return 1;
        }
        auto directoryInputs = collectDirectoryInputs(*inputDirectory);
        inputFiles.insert(inputFiles.end(), directoryInputs.begin(), directoryInputs.end());
    }

    if (inputFiles.empty()) {
        printError("InputMissing", "No input images were provided");
        return 1;
    }

    requireDistinctOutput(*outputPath, {stackOptions.alignmentReference}, inputFiles);
    const photonstack::Stacker stacker;
    if (method == "average") {
        stackOptions.method = photonstack::StackMethod::Average;
    } else if (method == "weighted") {
        stackOptions.method = photonstack::StackMethod::WeightedAverage;
    } else if (method == "maximum") {
        stackOptions.method = photonstack::StackMethod::Maximum;
    } else if (method == "minimum") {
        stackOptions.method = photonstack::StackMethod::Minimum;
    } else if (method == "median") {
        stackOptions.method = photonstack::StackMethod::Median;
    } else if (method == "sigma") {
        stackOptions.method = photonstack::StackMethod::SigmaClip;
    } else if (method == "winsorized") {
        stackOptions.method = photonstack::StackMethod::WinsorizedSigmaClip;
        stackOptions.winsorizedSigma.sigmaLow = stackOptions.sigma.sigmaLow;
        stackOptions.winsorizedSigma.sigmaHigh = stackOptions.sigma.sigmaHigh;
    } else {
        stackOptions.method = photonstack::StackMethod::PercentileClip;
    }
    stackOptions.progress = [&](const photonstack::StackProgress& event) {
        const char* stage = "read";
        switch (event.stage) {
        case photonstack::StackProgressStage::Reading:
            stage = "read";
            break;
        case photonstack::StackProgressStage::Aligning:
            stage = "align";
            break;
        case photonstack::StackProgressStage::Caching:
            stage = "cache";
            break;
        case photonstack::StackProgressStage::Accumulating:
            stage = "accumulate";
            break;
        case photonstack::StackProgressStage::Combining:
            stage = "combine";
            break;
        case photonstack::StackProgressStage::Finalizing:
            stage = "finalize";
            break;
        }
        const auto step = event.frame > 0 ? std::optional<std::size_t>(event.frame) : std::nullopt;
        const auto total = event.frame > 0 ? std::optional<std::size_t>(event.frameCount) : std::nullopt;
        printProgressEvent("stack", "stack", stage, 0.02 + event.progress * 0.88, step, total);
    };
    const auto stackResult = stacker.stack(inputFiles, stackOptions);
    checkResult(stackResult);

    writeWithProgress(stackResult.image, *outputPath, "stack", "stack");

    std::cout << "{\n"
              << "  \"type\": \"complete\",\n"
              << "  \"command\": \"stack\",\n"
              << "  \"fitsValues\": \"scientific\",\n"
              << "  \"fitsDebayer\": " << (stackOptions.debayerFits ? "true" : "false") << ",\n"
              << "  \"fitsDemosaic\": \"" << (stackOptions.fitsDemosaic == photonstack::FitsDemosaic::MalvarGuarded ? "malvar-guarded" : stackOptions.fitsDemosaic == photonstack::FitsDemosaic::Ratio ? "ratio" : stackOptions.fitsDemosaic == photonstack::FitsDemosaic::Menon ? "menon" : stackOptions.fitsDemosaic == photonstack::FitsDemosaic::Malvar ? "malvar" : "bilinear") << "\",\n"
              << "  \"interpolation\": \"" << (stackOptions.interpolation == photonstack::RegistrationInterpolation::Bicubic ? "bicubic" : "bilinear") << "\",\n"
              << "  \"normalizeBackground\": " << (stackOptions.normalizeBackground ? "true" : "false") << ",\n"
              << "  \"method\": \"" << jsonEscape(method) << "\",\n"
              << "  \"align\": \""
              << (stackOptions.alignDistortion
                      ? "distortion"
                      : (stackOptions.alignAffine ? "affine"
                                                  : (stackOptions.alignSimilarity
                                                         ? "similarity"
                                                         : (stackOptions.alignTranslation ? "translation" : "none"))))
              << "\",\n"
              << "  \"frames\": " << inputFiles.size() << ",\n"
              << "  \"alignedFrames\": " << stackResult.alignedFrames << ",\n"
              << "  \"alignmentFallbacks\": " << stackResult.alignmentFallbacks << ",\n"
              << "  \"centroidRefinedFrames\": " << stackResult.centroidRefinedFrames << ",\n"
              << "  \"centroidRefinementFallbacks\": " << stackResult.centroidRefinementFallbacks << ",\n"
              << "  \"centroidAffineFrames\": " << stackResult.centroidAffineFrames << ",\n"
              << "  \"centroidSimilarityRetainedFrames\": " << stackResult.centroidSimilarityRetainedFrames << ",\n"
              << "  \"minimumAlignmentMatches\": " << stackResult.minimumAlignmentMatches << ",\n"
              << "  \"output\": \"" << jsonEscape(outputPath->string()) << "\"\n"
              << "}\n";
    return 0;
}

int drizzleImages(const Arguments& args) {
    std::optional<std::filesystem::path> outputPath;
    photonstack::DrizzleOptions options;
    std::vector<std::filesystem::path> inputFiles;

    for (std::size_t i = 0; i < args.size(); ++i) {
        const auto& arg = args[i];
        const Option option(args, i);
        if (arg == "--output") {
            outputPath = option.image();
        } else if (arg == "--scale") {
            options.scale = option.integer("an integer between 1 and 4");
        } else if (arg == "--align") {
            const auto mode = option.value("none, translation, similarity, affine, or distortion");
            if (mode == "none") {
                options.alignment = photonstack::DrizzleAlignment::None;
            } else if (mode == "translation") {
                options.alignment = photonstack::DrizzleAlignment::Translation;
            } else if (mode == "similarity") {
                options.alignment = photonstack::DrizzleAlignment::Similarity;
            } else if (mode == "affine") {
                options.alignment = photonstack::DrizzleAlignment::Affine;
            } else if (mode == "distortion") {
                options.alignment = photonstack::DrizzleAlignment::Distortion;
            } else {
                printError("ArgumentInvalid", "--align must be none, translation, similarity, affine, or distortion");
                return 1;
            }
        } else if (arg == "--no-align") {
            options.alignment = photonstack::DrizzleAlignment::None;
        } else if (arg == "--pixfrac") {
            options.pixfrac = option.number("a number greater than 0 and no greater than 1");
        } else if (arg == "--match-tolerance") {
            options.registration.matchTolerance = option.number("a positive number");
        } else {
            inputFiles.emplace_back(arg);
        }
    }

    if (!outputPath.has_value()) {
        printError("ArgumentMissing", "drizzle requires --output <image>");
        return 1;
    }
    if (inputFiles.empty()) {
        printError("InputMissing", "drizzle requires at least one input image");
        return 1;
    }
    requireDistinctOutput(*outputPath, {}, inputFiles);

    options.progress = [&](const photonstack::DrizzleProgress& event) {
        const char* stage = "read";
        switch (event.stage) {
        case photonstack::DrizzleProgressStage::Reading:
            stage = "read";
            break;
        case photonstack::DrizzleProgressStage::Aligning:
            stage = "align";
            break;
        case photonstack::DrizzleProgressStage::Accumulating:
            stage = "accumulate";
            break;
        case photonstack::DrizzleProgressStage::Normalizing:
            stage = "normalize";
            break;
        }
        const auto step = event.frame > 0 ? std::optional<std::size_t>(event.frame) : std::nullopt;
        const auto total = event.frame > 0 ? std::optional<std::size_t>(event.frameCount) : std::nullopt;
        printProgressEvent("drizzle", "drizzle", stage, 0.02 + event.progress * 0.88, step, total);
    };

    const photonstack::DrizzleStacker drizzle;
    const auto result = drizzle.drizzle(inputFiles, options);
    checkResult(result);

    writeWithProgress(result.image, *outputPath, "drizzle", "drizzle");
    std::cout << "{\n"
              << "  \"type\": \"complete\",\n"
              << "  \"command\": \"drizzle\",\n"
              << "  \"fitsValues\": \"scientific\",\n"
              << "  \"scale\": " << options.scale << ",\n"
              << "  \"pixfrac\": " << options.pixfrac << ",\n"
              << "  \"alignment\": \""
              << (options.alignment == photonstack::DrizzleAlignment::Distortion
                      ? "distortion"
                      : (options.alignment == photonstack::DrizzleAlignment::Affine
                             ? "affine"
                             : (options.alignment == photonstack::DrizzleAlignment::Similarity
                                    ? "similarity"
                                    : (options.alignment == photonstack::DrizzleAlignment::Translation
                                           ? "translation"
                                           : "none"))))
              << "\",\n"
              << "  \"alignedFrames\": " << result.alignedFrames << ",\n"
              << "  \"alignmentFallbacks\": " << result.alignmentFallbacks << ",\n"
              << "  \"minimumAlignmentMatches\": " << result.minimumAlignmentMatches << ",\n"
              << "  \"width\": " << result.image.width << ",\n"
              << "  \"height\": " << result.image.height << ",\n"
              << "  \"output\": \"" << jsonEscape(outputPath->string()) << "\"\n"
              << "}\n";
    return 0;
}

} // namespace photonstack::cli
