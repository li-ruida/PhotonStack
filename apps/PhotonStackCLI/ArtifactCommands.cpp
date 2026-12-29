#include "ImageCommands.hpp"
#include "CommandOutput.hpp"
#include "ImageCommandSupport.hpp"
#include "photonstack/ArtifactTrailRemover.hpp"
#include "photonstack/CloudRemoval.hpp"
#include "photonstack/FitsCodec.hpp"
#include "photonstack/MeteorLayerComposer.hpp"
#include "photonstack/ScientificDisplayBridge.hpp"
#include <iostream>
#include <algorithm>
#include <cctype>
#include <cmath>
#include <numeric>
#include <utility>

namespace photonstack::cli {

namespace {
std::vector<std::string> splitDelimitedList(const std::string& value, char delimiter, bool preserveEmpty = false) {
    std::vector<std::string> parts;
    std::size_t start = 0;
    while (start <= value.size()) {
        const auto position = value.find(delimiter, start);
        const auto token = value.substr(
            start,
            position == std::string::npos ? std::string::npos : position - start
        );
        if (preserveEmpty || !token.empty()) {
            parts.push_back(token);
        }
        if (position == std::string::npos) {
            break;
        }
        start = position + 1;
    }
    return parts;
}

photonstack::ArtifactTrailKind parseArtifactTrailKind(const std::string& value) {
    if (value == "airplane") {
        return photonstack::ArtifactTrailKind::Airplane;
    }
    if (value == "drone") {
        return photonstack::ArtifactTrailKind::Drone;
    }
    if (value == "satellite") {
        return photonstack::ArtifactTrailKind::Satellite;
    }
    if (value == "meteor") {
        return photonstack::ArtifactTrailKind::Meteor;
    }
    throw std::invalid_argument("unknown artifact trail kind");
}

std::vector<photonstack::ArtifactTrail> parseDetectedArtifactTrailsV1(const std::string& value) {
    std::vector<photonstack::ArtifactTrail> trails;
    if (value.empty()) {
        return trails;
    }
    for (const auto& encodedTrail : splitDelimitedList(value, ';')) {
        const auto fields = splitDelimitedList(encodedTrail, '|', true);
        if (fields.size() != 13) {
            throw std::invalid_argument("artifact trail field count");
        }
        photonstack::ArtifactTrail trail;
        trail.kind = parseArtifactTrailKind(fields[0]);
        trail.confidence = parseFiniteFloat(fields[1]);
        trail.x1 = parseFiniteFloat(fields[2]);
        trail.y1 = parseFiniteFloat(fields[3]);
        trail.x2 = parseFiniteFloat(fields[4]);
        trail.y2 = parseFiniteFloat(fields[5]);
        trail.length = parseFiniteFloat(fields[6]);
        trail.width = parseFiniteFloat(fields[7]);
        trail.meanBrightness = parseFiniteFloat(fields[8]);
        trail.weight = parseFiniteFloat(fields[9]);
        trail.peakPosition = parseFiniteFloat(fields[10]);
        trail.taperScore = parseFiniteFloat(fields[11]);
        trail.angleRadians = std::atan2(trail.y2 - trail.y1, trail.x2 - trail.x1);
        if (trail.confidence < 0.0F || trail.confidence > 1.0F || trail.length < 0.0F || trail.width <= 0.0F ||
            trail.peakPosition < 0.0F || trail.peakPosition > 1.0F) {
            throw std::invalid_argument("artifact trail field range");
        }
        if (!fields[12].empty()) {
            for (const auto& encodedPoint : splitDelimitedList(fields[12], ',')) {
                const auto coordinates = splitDelimitedList(encodedPoint, ':', true);
                if (coordinates.size() != 2) {
                    throw std::invalid_argument("artifact trail path point");
                }
                trail.path.push_back({
                    .x = parseFiniteFloat(coordinates[0]),
                    .y = parseFiniteFloat(coordinates[1]),
                });
            }
        }
        trails.push_back(std::move(trail));
    }
    return trails;
}

} // namespace

int processArtifacts(const std::string& mode, const Arguments& args) {
    std::optional<std::filesystem::path> inputPath;
    std::optional<std::filesystem::path> outputPath;
    photonstack::ArtifactTrailOptions options;
    photonstack::ImageReadOptions readOptions;
    readOptions.raw.linearOutput = false;

    for (std::size_t i = 0; i < args.size(); ++i) {
        const auto& arg = args[i];
        const Option option(args, i);
        if (arg == "--input") {
            inputPath = option.image();
        } else if (arg == "--output") {
            outputPath = option.image();
        } else if (arg == "--sigma-threshold") {
            options.sigmaThreshold = option.number();
        } else if (arg == "--min-peak") {
            options.minPeak = option.number();
        } else if (arg == "--min-length") {
            options.minLength = option.number();
        } else if (arg == "--airplane-length") {
            options.airplaneLength = option.number();
        } else if (arg == "--max-width") {
            options.maxWidth = option.number();
        } else if (arg == "--mask-radius") {
            options.maskRadius = option.integer();
        } else if (arg == "--inpaint-radius") {
            options.inpaintRadius = option.integer();
        } else if (arg == "--preserve-meteors") {
            options.preserveMeteors = option.onOff();
        } else if (arg == "--include-meteors") {
            options.includeMeteors = option.onOff();
        } else if (arg.rfind("--raw-", 0) == 0) {
            parseRawDecodeArgument(args, i, readOptions.raw);
        } else if (arg == "--remove-kinds") {
            if (i + 1 >= args.size()) {
                printError("ArgumentMissing", "--remove-kinds requires a comma-separated list");
                return 1;
            }
            options.removeAirplanes = false;
            options.removeDrones = false;
            options.removeSatellites = false;
            options.removeMeteors = false;
            for (const auto& kind : splitDelimitedList(args[++i], ',')) {
                if (kind == "airplane" || kind == "airplanes") {
                    options.removeAirplanes = true;
                } else if (kind == "drone" || kind == "drones") {
                    options.removeDrones = true;
                } else if (kind == "satellite" || kind == "satellites") {
                    options.removeSatellites = true;
                } else if (kind == "meteor" || kind == "meteors") {
                    options.removeMeteors = true;
                    options.preserveMeteors = false;
                } else {
                    printError("ArgumentInvalid", "--remove-kinds supports airplane, drone, satellite, and meteor");
                    return 1;
                }
            }
        } else if (arg == "--selected-indices") {
            if (i + 1 >= args.size()) {
                printError("ArgumentMissing", "--selected-indices requires a comma-separated list");
                return 1;
            }
            try {
                for (const auto& token : splitDelimitedList(args[++i], ',')) {
                    options.selectedIndices.push_back(parseUnsignedInteger<std::size_t>(token));
                }
            } catch (const std::exception&) {
                printError("ArgumentInvalid", "--selected-indices must contain zero-based integer indices");
                return 1;
            }
        } else if (arg == "--detected-trails-v1") {
            if (i + 1 >= args.size()) {
                printError("ArgumentMissing", "--detected-trails-v1 requires encoded trail geometry");
                return 1;
            }
            try {
                options.detectedTrails = parseDetectedArtifactTrailsV1(args[++i]);
                options.useDetectedTrails = true;
            } catch (const std::exception&) {
                printError("ArgumentInvalid", "--detected-trails-v1 contains invalid trail geometry");
                return 1;
            }
        } else {
            printError("ArgumentInvalid", "Unknown artifacts argument: " + arg);
            return 1;
        }
    }

    if (!inputPath.has_value()) {
        printError("ArgumentMissing", "artifacts " + mode + " requires --input <image>");
        return 1;
    }
    if (mode == "remove" && !outputPath.has_value()) {
        printError("ArgumentMissing", "artifacts remove requires --output <image>");
        return 1;
    }
    const bool scientificBridge = mode == "remove" && photonstack::isFitsPath(*outputPath);
    if (scientificBridge && !photonstack::isFitsPath(*inputPath)) {
        printError(
            "ScientificBridgeUnsupported",
            "Scientific artifact removal requires a FITS input when the output is FITS"
        );
        return 1;
    }
    if (scientificBridge) {
        readOptions.fits.maskNonFinitePixels = true;
    }

    const std::string progressCommand = "artifacts " + mode;
    printProgressEvent("artifacts", progressCommand, "read", 0.02);
    if (mode == "remove") requireDistinctOutput(*outputPath, {inputPath});
    const photonstack::ImageCodec codec;
    const auto readResult = codec.read(*inputPath, readOptions);
    checkResult(readResult);
    printProgressEvent("artifacts", progressCommand, "read", 0.07);
    std::optional<photonstack::ImageBuffer> scientificSource;
    if (scientificBridge) {
        auto scientificRead = codec.read(*inputPath, scientificFitsReadOptions());
        checkResult(scientificRead);
        scientificSource = std::move(scientificRead.image);
    }

    const double engineEnd = mode == "remove" ? 0.90 : 0.98;
    options.progress = [&](const photonstack::ArtifactTrailProgress& event) {
        const char* stage = "analyze";
        switch (event.stage) {
        case photonstack::ArtifactTrailProgressStage::Analyzing:
            stage = "analyze";
            break;
        case photonstack::ArtifactTrailProgressStage::Components:
            stage = "components";
            break;
        case photonstack::ArtifactTrailProgressStage::Navigation:
            stage = "navigation";
            break;
        case photonstack::ArtifactTrailProgressStage::PatternSearch:
            stage = "patterns";
            break;
        case photonstack::ArtifactTrailProgressStage::Refining:
            stage = "refine";
            break;
        case photonstack::ArtifactTrailProgressStage::Masking:
            stage = "mask";
            break;
        case photonstack::ArtifactTrailProgressStage::Inpainting:
            stage = "inpaint";
            break;
        case photonstack::ArtifactTrailProgressStage::Cleaning:
            stage = "clean";
            break;
        }
        std::optional<std::size_t> step;
        std::optional<std::size_t> total;
        if (event.item > 0 && event.itemCount > 0) {
            step = event.item;
            total = event.itemCount;
        } else if (event.row > 0 && event.rowCount > 0) {
            step = event.row;
            total = event.rowCount;
        }
        printProgressEvent("artifacts", progressCommand, stage,
                           0.08 + event.progress * (engineEnd - 0.08), step, total);
    };

    const photonstack::ArtifactTrailRemover remover;
    auto result = mode == "remove" ? remover.remove(readResult.image, options)
                                   : remover.detect(readResult.image, options, false);
    checkResult(result);
    std::size_t bridgedSamples = 0;
    if (mode == "remove") {
        if (scientificBridge) {
            auto bridgeResult = photonstack::ScientificDisplayBridge().applyCorrections(
                *scientificSource,
                readResult.image,
                result.image
            );
            checkResult(bridgeResult);
            result.image = std::move(bridgeResult.image);
            bridgedSamples = bridgeResult.correctedSamples;
        }
        writeWithProgress(result.image, *outputPath, "artifacts", "artifacts remove");
    }

    std::cout << "{\n"
              << "  \"type\": \"complete\",\n"
              << "  \"command\": \"artifacts " << jsonEscape(mode) << "\",\n"
              << "  \"valueDomain\": \"" << (scientificBridge ? "scientific-bridge" : "display") << "\",\n"
              << "  \"bridgedSamples\": " << bridgedSamples << ",\n"
              << "  \"width\": " << readResult.image.width << ",\n"
              << "  \"height\": " << readResult.image.height << ",\n"
              << "  \"trails\": " << result.trails.size() << ",\n"
              << "  \"removedTrails\": " << result.removedTrails << ",\n"
              << "  \"protectedMeteors\": " << result.protectedMeteors << ",\n"
              << "  \"items\": [\n";
    for (std::size_t i = 0; i < result.trails.size(); ++i) {
        const auto& trail = result.trails[i];
        std::cout << "    {\"kind\":\"" << photonstack::toString(trail.kind) << "\","
                  << "\"confidence\":" << trail.confidence << ","
                  << "\"x1\":" << trail.x1 << ","
                  << "\"y1\":" << trail.y1 << ","
                  << "\"x2\":" << trail.x2 << ","
                  << "\"y2\":" << trail.y2 << ","
                  << "\"length\":" << trail.length << ","
                  << "\"width\":" << trail.width << ","
                  << "\"meanBrightness\":" << trail.meanBrightness << ","
                  << "\"weight\":" << trail.weight << ","
                  << "\"peakPosition\":" << trail.peakPosition << ","
                  << "\"taperScore\":" << trail.taperScore << ","
                  << "\"colorVariance\":" << trail.colorVariance << ","
                  << "\"warmEvidence\":" << trail.warmEvidence << ","
                  << "\"coherentParallelGroup\":" << (trail.coherentParallelGroup ? "true" : "false") << ","
                  << "\"verifiedContinuousSatellite\":"
                  << (trail.verifiedContinuousSatellite ? "true" : "false") << ","
                  << "\"verifiedSegmentedSatelliteChain\":"
                  << (trail.verifiedSegmentedSatelliteChain ? "true" : "false") << ","
                  << "\"strongAsymmetricMeteor\":" << (trail.strongAsymmetricMeteor ? "true" : "false");
        if (trail.path.size() >= 2) {
            std::cout << ",\"path\":[";
            for (std::size_t pathIndex = 0; pathIndex < trail.path.size(); ++pathIndex) {
                const auto& point = trail.path[pathIndex];
                std::cout << "{\"x\":" << point.x << ",\"y\":" << point.y << "}";
                if (pathIndex + 1 < trail.path.size()) {
                    std::cout << ",";
                }
            }
            std::cout << "]";
        }
        std::cout << "}";
        if (i + 1 < result.trails.size()) {
            std::cout << ",";
        }
        std::cout << "\n";
    }
    std::cout << "  ]";
    if (outputPath.has_value()) {
        std::cout << ",\n  \"output\": \"" << jsonEscape(outputPath->string()) << "\"\n";
    } else {
        std::cout << "\n";
    }
    std::cout << "}\n";
    return 0;
}

int cleanArtifactSequence(const Arguments& args) {
    struct FrameSummary {
        bool ok = false;
        std::string input;
        std::string output;
        std::string errorCode;
        std::string message;
        std::vector<std::size_t> selectedIndices;
        std::size_t trails = 0;
        std::size_t removedTrails = 0;
        std::size_t protectedMeteors = 0;
        std::size_t recurrentTrails = 0;
    };

    std::optional<std::filesystem::path> inputDirectory;
    std::optional<std::filesystem::path> outputDirectory;
    std::vector<std::filesystem::path> inputFiles;
    photonstack::ArtifactTrailOptions options;
    photonstack::ImageReadOptions readOptions;
    readOptions.raw.linearOutput = false;
    std::string outputFormat = "tiff";
    std::string prefix = "clean-";
    float minWeight = 0.30F;
    float sequenceMinLength = 36.0F;
    float sequenceMinBrightness = 0.020F;
    std::size_t recurrenceThreshold = 2;

    for (std::size_t i = 0; i < args.size(); ++i) {
        const auto& arg = args[i];
        const Option option(args, i);
        if (arg == "--input") {
            inputDirectory = option.value("a directory path");
        } else if (arg == "--output-dir") {
            outputDirectory = option.value("a directory path");
        } else if (arg == "--output-format") {
            outputFormat = option.value("tiff or png");
            std::transform(outputFormat.begin(), outputFormat.end(), outputFormat.begin(),
                           [](unsigned char c) { return static_cast<char>(std::tolower(c)); });
            if (outputFormat != "tiff" && outputFormat != "tif" && outputFormat != "png") {
                printError("ArgumentInvalid", "--output-format must be tiff or png");
                return 1;
            }
        } else if (arg == "--prefix") {
            prefix = option.value("a filename prefix");
        } else if (arg == "--min-weight") {
            minWeight = option.number();
            minWeight = std::clamp(minWeight, 0.0F, 1.0F);
        } else if (arg == "--sequence-min-length") {
            sequenceMinLength = option.number();
            sequenceMinLength = std::max(0.0F, sequenceMinLength);
        } else if (arg == "--sequence-min-brightness") {
            sequenceMinBrightness = option.number();
            sequenceMinBrightness = std::max(0.0F, sequenceMinBrightness);
        } else if (arg == "--recurrence-threshold") {
            recurrenceThreshold = option.integer<std::size_t>("a non-negative integer");
        } else if (arg == "--sigma-threshold") {
            options.sigmaThreshold = option.number();
        } else if (arg == "--min-peak") {
            options.minPeak = option.number();
        } else if (arg == "--min-length") {
            options.minLength = option.number();
        } else if (arg == "--airplane-length") {
            options.airplaneLength = option.number();
        } else if (arg == "--max-width") {
            options.maxWidth = option.number();
        } else if (arg == "--mask-radius") {
            options.maskRadius = option.integer();
        } else if (arg == "--inpaint-radius") {
            options.inpaintRadius = option.integer();
        } else if (arg == "--preserve-meteors") {
            options.preserveMeteors = option.onOff();
        } else if (arg.rfind("--raw-", 0) == 0) {
            parseRawDecodeArgument(args, i, readOptions.raw);
        } else if (arg == "--remove-kinds") {
            if (i + 1 >= args.size()) {
                printError("ArgumentMissing", "--remove-kinds requires a comma-separated list");
                return 1;
            }
            options.removeAirplanes = false;
            options.removeDrones = false;
            options.removeSatellites = false;
            options.removeMeteors = false;
            for (const auto& kind : splitDelimitedList(args[++i], ',')) {
                if (kind == "airplane" || kind == "airplanes") {
                    options.removeAirplanes = true;
                } else if (kind == "drone" || kind == "drones") {
                    options.removeDrones = true;
                } else if (kind == "satellite" || kind == "satellites") {
                    options.removeSatellites = true;
                } else if (kind == "meteor" || kind == "meteors") {
                    options.removeMeteors = true;
                    options.preserveMeteors = false;
                } else {
                    printError("ArgumentInvalid", "--remove-kinds supports airplane, drone, satellite, and meteor");
                    return 1;
                }
            }
        } else {
            inputFiles.emplace_back(arg);
        }
    }

    if (!inputDirectory.has_value() && inputFiles.empty()) {
        printError("ArgumentMissing", "artifacts clean-sequence requires --input <directory> or image paths");
        return 1;
    }
    if (!outputDirectory.has_value()) {
        printError("ArgumentMissing", "artifacts clean-sequence requires --output-dir <directory>");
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

    const auto outputExtension = outputFormat == "png" ? std::string(".png") : std::string(".tiff");
    BatchOutputPaths outputs(*outputDirectory, prefix, outputExtension, inputFiles);


    auto centerX = [](const photonstack::ArtifactTrail& trail) {
        return (trail.x1 + trail.x2) * 0.5F;
    };
    auto centerY = [](const photonstack::ArtifactTrail& trail) {
        return (trail.y1 + trail.y2) * 0.5F;
    };
    auto angleDelta = [](float a, float b) {
        constexpr float pi = 3.14159265358979323846F;
        float delta = std::fabs(a - b);
        while (delta > pi) {
            delta -= pi;
        }
        return std::min(delta, pi - delta);
    };
    auto overlap = [&](const photonstack::ArtifactTrail& a, const photonstack::ArtifactTrail& b) {
        if (angleDelta(a.angleRadians, b.angleRadians) > 0.18F) {
            return false;
        }
        const float unitX = std::cos(a.angleRadians);
        const float unitY = std::sin(a.angleRadians);
        const float normalX = -unitY;
        const float normalY = unitX;
        const float normalDistance = std::fabs((centerX(a) - centerX(b)) * normalX + (centerY(a) - centerY(b)) * normalY);
        if (normalDistance > std::max(8.0F, (a.width + b.width) * 1.6F)) {
            return false;
        }
        const float a1 = a.x1 * unitX + a.y1 * unitY;
        const float a2 = a.x2 * unitX + a.y2 * unitY;
        const float b1 = b.x1 * unitX + b.y1 * unitY;
        const float b2 = b.x2 * unitX + b.y2 * unitY;
        const float left = std::max(std::min(a1, a2), std::min(b1, b2));
        const float right = std::min(std::max(a1, a2), std::max(b1, b2));
        return std::max(0.0F, right - left) >= std::min(a.length, b.length) * 0.40F;
    };
    auto removableKind = [&](photonstack::ArtifactTrailKind kind) {
        switch (kind) {
        case photonstack::ArtifactTrailKind::Airplane:
            return options.removeAirplanes;
        case photonstack::ArtifactTrailKind::Drone:
            return options.removeDrones;
        case photonstack::ArtifactTrailKind::Satellite:
            return options.removeSatellites;
        case photonstack::ArtifactTrailKind::Meteor:
            return options.removeMeteors && !options.preserveMeteors;
        case photonstack::ArtifactTrailKind::Unknown:
            return false;
        }
        return false;
    };

    const photonstack::ImageCodec codec;
    const photonstack::ArtifactTrailRemover remover;
    std::vector<FrameSummary> frames(inputFiles.size());
    std::vector<std::vector<photonstack::ArtifactTrail>> detectedTrails(inputFiles.size());
    std::size_t failedFrames = 0;
    std::size_t totalTrails = 0;
    const std::size_t totalSteps = inputFiles.size() * 2;

    for (std::size_t frameIndex = 0; frameIndex < inputFiles.size(); ++frameIndex) {
        auto& frame = frames[frameIndex];
        frame.input = inputFiles[frameIndex].string();
        frame.output = outputs.next(inputFiles[frameIndex]).string();

        auto readResult = codec.read(inputFiles[frameIndex], readOptions);
        if (!readResult.ok) {
            frame.errorCode = readResult.errorCode;
            frame.message = readResult.message;
            ++failedFrames;
            printProgressEvent("clean-sequence", "artifacts clean-sequence", "read-failed",
                               static_cast<double>(frameIndex + 1) / static_cast<double>(std::max<std::size_t>(totalSteps, 1)),
                               frameIndex + 1, totalSteps);
            continue;
        }

        auto detectResult = remover.detect(readResult.image, options, false);
        if (!detectResult.ok) {
            frame.errorCode = detectResult.errorCode;
            frame.message = detectResult.message;
            ++failedFrames;
            printProgressEvent("clean-sequence", "artifacts clean-sequence", "detect-failed",
                               static_cast<double>(frameIndex + 1) / static_cast<double>(std::max<std::size_t>(totalSteps, 1)),
                               frameIndex + 1, totalSteps);
            continue;
        }

        detectedTrails[frameIndex] = std::move(detectResult.trails);
        frame.trails = detectedTrails[frameIndex].size();
        frame.protectedMeteors = detectResult.protectedMeteors;
        totalTrails += frame.trails;
        printProgressEvent("clean-sequence", "artifacts clean-sequence", "detected",
                           static_cast<double>(frameIndex + 1) / static_cast<double>(std::max<std::size_t>(totalSteps, 1)),
                           frameIndex + 1, totalSteps);
    }

    for (std::size_t frameIndex = 0; frameIndex < detectedTrails.size(); ++frameIndex) {
        for (std::size_t trailIndex = 0; trailIndex < detectedTrails[frameIndex].size(); ++trailIndex) {
            const auto& trail = detectedTrails[frameIndex][trailIndex];
            if (!removableKind(trail.kind) || trail.weight < minWeight || trail.length < sequenceMinLength ||
                trail.meanBrightness < sequenceMinBrightness) {
                continue;
            }

            std::size_t recurringFrames = 0;
            if (recurrenceThreshold > 0) {
                for (std::size_t otherFrame = 0; otherFrame < detectedTrails.size(); ++otherFrame) {
                    if (otherFrame == frameIndex) {
                        continue;
                    }
                    const auto repeated = std::any_of(
                        detectedTrails[otherFrame].begin(),
                        detectedTrails[otherFrame].end(),
                        [&](const photonstack::ArtifactTrail& otherTrail) {
                            return otherTrail.kind == trail.kind && overlap(trail, otherTrail);
                        });
                    if (repeated) {
                        ++recurringFrames;
                        if (recurringFrames >= recurrenceThreshold) {
                            break;
                        }
                    }
                }
            }

            if (recurrenceThreshold > 0 && recurringFrames >= recurrenceThreshold) {
                frames[frameIndex].recurrentTrails += 1;
                continue;
            }
            frames[frameIndex].selectedIndices.push_back(trailIndex);
        }
    }

    std::size_t cleanedFrames = 0;
    std::size_t removedTrails = 0;
    for (std::size_t frameIndex = 0; frameIndex < inputFiles.size(); ++frameIndex) {
        auto& frame = frames[frameIndex];
        if (!frame.errorCode.empty()) {
            continue;
        }

        auto readResult = codec.read(inputFiles[frameIndex], readOptions);
        if (!readResult.ok) {
            frame.errorCode = readResult.errorCode;
            frame.message = readResult.message;
            ++failedFrames;
            continue;
        }

        if (!frame.selectedIndices.empty()) {
            auto removeOptions = options;
            removeOptions.selectedIndices = frame.selectedIndices;
            auto removeResult = remover.remove(readResult.image, removeOptions);
            if (!removeResult.ok) {
                frame.errorCode = removeResult.errorCode;
                frame.message = removeResult.message;
                ++failedFrames;
                continue;
            }
            readResult.image = std::move(removeResult.image);
            frame.removedTrails = removeResult.removedTrails;
            frame.protectedMeteors = removeResult.protectedMeteors;
            removedTrails += frame.removedTrails;
            if (frame.removedTrails > 0) {
                ++cleanedFrames;
            }
        }

        const auto writeResult = codec.write(readResult.image, frame.output);
        frame.ok = writeResult.ok;
        frame.errorCode = writeResult.errorCode;
        frame.message = writeResult.ok ? (frame.selectedIndices.empty() ? "Copied unchanged frame" : "Cleaned transient trails")
                                       : writeResult.message;
        if (!writeResult.ok) {
            ++failedFrames;
        }
        printProgressEvent("clean-sequence", "artifacts clean-sequence", writeResult.ok ? "written" : "write-failed",
                           static_cast<double>(inputFiles.size() + frameIndex + 1) /
                               static_cast<double>(std::max<std::size_t>(totalSteps, 1)),
                           inputFiles.size() + frameIndex + 1, totalSteps);
    }

    const auto selectedTotal = std::accumulate(frames.begin(), frames.end(), std::size_t{0},
                                              [](std::size_t sum, const FrameSummary& frame) {
                                                  return sum + frame.selectedIndices.size();
                                              });
    const auto recurrentTotal = std::accumulate(frames.begin(), frames.end(), std::size_t{0},
                                               [](std::size_t sum, const FrameSummary& frame) {
                                                   return sum + frame.recurrentTrails;
                                               });

    std::cout << "{\n"
              << "  \"type\": \"" << (failedFrames == 0 ? "complete" : "partial") << "\",\n"
              << "  \"command\": \"artifacts clean-sequence\",\n"
              << "  \"frames\": " << frames.size() << ",\n"
              << "  \"cleanedFrames\": " << cleanedFrames << ",\n"
              << "  \"failedFrames\": " << failedFrames << ",\n"
              << "  \"trails\": " << totalTrails << ",\n"
              << "  \"selectedTrails\": " << selectedTotal << ",\n"
              << "  \"removedTrails\": " << removedTrails << ",\n"
              << "  \"recurrentTrails\": " << recurrentTotal << ",\n"
              << "  \"minWeight\": " << minWeight << ",\n"
              << "  \"sequenceMinLength\": " << sequenceMinLength << ",\n"
              << "  \"sequenceMinBrightness\": " << sequenceMinBrightness << ",\n"
              << "  \"recurrenceThreshold\": " << recurrenceThreshold << ",\n"
              << "  \"outputFormat\": \"" << jsonEscape(outputFormat) << "\",\n"
              << "  \"outputDirectory\": \"" << jsonEscape(outputDirectory->string()) << "\",\n"
              << "  \"items\": [\n";
    for (std::size_t frameIndex = 0; frameIndex < frames.size(); ++frameIndex) {
        const auto& frame = frames[frameIndex];
        std::cout << "    {\"ok\":" << (frame.ok ? "true" : "false")
                  << ",\"input\":\"" << jsonEscape(frame.input) << "\""
                  << ",\"output\":\"" << jsonEscape(frame.output) << "\""
                  << ",\"trails\":" << frame.trails
                  << ",\"removedTrails\":" << frame.removedTrails
                  << ",\"protectedMeteors\":" << frame.protectedMeteors
                  << ",\"recurrentTrails\":" << frame.recurrentTrails
                  << ",\"selectedIndices\":[";
        for (std::size_t index = 0; index < frame.selectedIndices.size(); ++index) {
            std::cout << frame.selectedIndices[index];
            if (index + 1 < frame.selectedIndices.size()) {
                std::cout << ",";
            }
        }
        std::cout << "]"
                  << ",\"errorCode\":\"" << jsonEscape(frame.errorCode) << "\""
                  << ",\"message\":\"" << jsonEscape(frame.message) << "\"}";
        if (frameIndex + 1 < frames.size()) {
            std::cout << ",";
        }
        std::cout << "\n";
    }
    std::cout << "  ]\n"
              << "}\n";
    return failedFrames == 0 ? 0 : 1;
}

int processMeteors(const std::string& mode, const Arguments& args) {
    std::optional<std::filesystem::path> inputPath;
    std::optional<std::filesystem::path> sourcePath;
    std::optional<std::filesystem::path> basePath;
    std::optional<std::filesystem::path> layerPath;
    std::optional<std::filesystem::path> outputPath;
    photonstack::MeteorLayerOptions options;
    photonstack::ImageReadOptions readOptions;
    readOptions.fits.maskNonFinitePixels = true;
    readOptions.raw.linearOutput = false;

    for (std::size_t i = 0; i < args.size(); ++i) {
        const auto& arg = args[i];
        const Option option(args, i);
        if (arg == "--input" || arg == "--source") {
            sourcePath = option.image();
            inputPath = sourcePath;
        } else if (arg == "--base") {
            basePath = option.image();
        } else if (arg == "--layer") {
            layerPath = option.image();
        } else if (arg == "--output") {
            outputPath = option.image();
        } else if (arg == "--min-confidence") {
            options.minConfidence = option.number();
        } else if (arg == "--mask-radius") {
            options.maskRadius = option.number();
        } else if (arg == "--feather-radius") {
            options.featherRadius = option.number();
        } else if (arg == "--opacity") {
            options.opacity = option.number();
        } else if (arg == "--sigma-threshold") {
            options.detection.sigmaThreshold = option.number();
        } else if (arg == "--min-peak") {
            options.detection.minPeak = option.number();
        } else if (arg == "--min-length") {
            options.detection.minLength = option.number();
        } else if (arg.rfind("--raw-", 0) == 0) {
            parseRawDecodeArgument(args, i, readOptions.raw);
        } else {
            printError("ArgumentInvalid", "Unknown meteors argument: " + arg);
            return 1;
        }
    }

    if (!outputPath.has_value()) {
        printError("ArgumentMissing", "meteors " + mode + " requires --output <image>");
        return 1;
    }
    if (mode == "extract" && !sourcePath.has_value()) {
        printError("ArgumentMissing", "meteors extract requires --input <image>");
        return 1;
    }
    if (mode == "restore" && (!basePath.has_value() || !sourcePath.has_value())) {
        printError("ArgumentMissing", "meteors restore requires --base <stacked> and --source <image>");
        return 1;
    }
    if (mode == "compose" && (!basePath.has_value() || !layerPath.has_value())) {
        printError("ArgumentMissing", "meteors compose requires --base <stacked> and --layer <png>");
        return 1;
    }

    const bool scientificOutput = photonstack::isFitsPath(*outputPath);
    if (scientificOutput) {
        const bool compatibleScientificInputs =
            (mode == "extract" && sourcePath.has_value() && photonstack::isFitsPath(*sourcePath)) ||
            (mode == "restore" && basePath.has_value() && sourcePath.has_value() &&
             photonstack::isFitsPath(*basePath) && photonstack::isFitsPath(*sourcePath)) ||
            (mode == "compose" && basePath.has_value() && layerPath.has_value() &&
             photonstack::isFitsPath(*basePath) && photonstack::isFitsPath(*layerPath));
        if (!compatibleScientificInputs) {
            printError(
                "ScientificBridgeUnsupported",
                "Scientific meteor output requires FITS source, base, and layer inputs used by the selected mode"
            );
            return 1;
        }
    }

    requireDistinctOutput(*outputPath, {inputPath, basePath, sourcePath, layerPath});
    const photonstack::ImageCodec codec;
    const photonstack::MeteorLayerComposer composer;
    photonstack::MeteorLayerResult result;

    if (mode == "extract") {
        const auto detectionRead = codec.read(*sourcePath, readOptions);
        checkResult(detectionRead);
        if (scientificOutput) {
            const auto sourceRead = codec.read(*sourcePath, scientificFitsReadOptions());
            checkResult(sourceRead);
            result = composer.extractUsingDetectionImage(sourceRead.image, detectionRead.image, options);
        } else {
            result = composer.extract(detectionRead.image, options);
        }
        if (result.ok) {
            const auto writeResult = codec.write(result.layer, *outputPath);
            checkResult(writeResult);
        }
    } else if (mode == "restore") {
        const auto sourceDetectionRead = codec.read(*sourcePath, readOptions);
        checkResult(sourceDetectionRead);
        const auto effectiveReadOptions = scientificOutput ? scientificFitsReadOptions() : readOptions;
        const auto baseRead = codec.read(*basePath, effectiveReadOptions);
        checkResult(baseRead);
        if (scientificOutput) {
            const auto sourceRead = codec.read(*sourcePath, effectiveReadOptions);
            checkResult(sourceRead);
            result = composer.restoreUsingDetectionImage(
                baseRead.image,
                sourceRead.image,
                sourceDetectionRead.image,
                options
            );
        } else {
            result = composer.restore(baseRead.image, sourceDetectionRead.image, options);
        }
        if (result.ok) {
            const auto writeResult = codec.write(result.image, *outputPath);
            checkResult(writeResult);
        }
    } else if (mode == "compose") {
        const auto effectiveReadOptions = scientificOutput ? scientificFitsReadOptions() : readOptions;
        const auto baseRead = codec.read(*basePath, effectiveReadOptions);
        checkResult(baseRead);
        const auto layerRead = codec.read(*layerPath, effectiveReadOptions);
        checkResult(layerRead);
        result = composer.compose(baseRead.image, layerRead.image, options);
        if (result.ok) {
            const auto writeResult = codec.write(result.image, *outputPath);
            checkResult(writeResult);
        }
    } else {
        printError("ArgumentInvalid", "Usage: photonstack meteors extract|restore|compose ...");
        return 1;
    }

    checkResult(result);

    std::cout << "{\n"
              << "  \"type\": \"complete\",\n"
              << "  \"command\": \"meteors " << jsonEscape(mode) << "\",\n"
              << "  \"valueDomain\": \"" << (scientificOutput ? "scientific-mask-transfer" : "display") << "\",\n"
              << "  \"meteors\": " << result.meteors.size() << ",\n"
              << "  \"restoredMeteors\": " << result.restoredMeteors << ",\n"
              << "  \"output\": \"" << jsonEscape(outputPath->string()) << "\",\n"
              << "  \"items\": [\n";
    for (std::size_t i = 0; i < result.meteors.size(); ++i) {
        const auto& trail = result.meteors[i];
        std::cout << "    {\"confidence\":" << trail.confidence << ","
                  << "\"x1\":" << trail.x1 << ","
                  << "\"y1\":" << trail.y1 << ","
                  << "\"x2\":" << trail.x2 << ","
                  << "\"y2\":" << trail.y2 << ","
                  << "\"length\":" << trail.length << ","
                  << "\"width\":" << trail.width << ","
                  << "\"meanBrightness\":" << trail.meanBrightness << ","
                  << "\"weight\":" << trail.weight << "}";
        if (i + 1 < result.meteors.size()) {
            std::cout << ",";
        }
        std::cout << "\n";
    }
    std::cout << "  ]\n"
              << "}\n";
    (void)inputPath;
    return 0;
}

int processClouds(const std::string& mode, const Arguments& args) {
    std::optional<std::filesystem::path> inputPath;
    std::optional<std::filesystem::path> outputPath;
    std::vector<std::filesystem::path> temporalReferences;
    photonstack::CloudRemovalOptions options;

    for (std::size_t i = 0; i < args.size(); ++i) {
        const auto& arg = args[i];
        const Option option(args, i);
        if (arg == "--input") {
            inputPath = option.image();
        } else if (arg == "--reference") {
            if (i + 1 >= args.size()) {
                printError("ArgumentMissing", "--reference requires an image path");
                return 1;
            }
            temporalReferences.emplace_back(args[++i]);
        } else if (arg == "--output") {
            outputPath = option.image();
        } else if (arg == "--grid-x") {
            options.columns = option.integer();
        } else if (arg == "--grid-y") {
            options.rows = option.integer();
        } else if (arg == "--min-brightness-delta") {
            options.minBrightnessDelta = option.number();
        } else if (arg == "--min-coverage") {
            options.minCoverage = option.number();
        } else if (arg == "--strength") {
            options.strength = option.number();
        } else if (arg == "--feather-radius") {
            options.featherRadius = option.number();
        } else if (arg == "--selected-indices") {
            if (i + 1 >= args.size()) {
                printError("ArgumentMissing", "--selected-indices requires a comma-separated list");
                return 1;
            }
            try {
                for (const auto& token : splitDelimitedList(args[++i], ',')) {
                    options.selectedIndices.push_back(parseUnsignedInteger<std::size_t>(token));
                }
            } catch (const std::exception&) {
                printError("ArgumentInvalid", "--selected-indices must contain zero-based integer indices");
                return 1;
            }
        } else {
            printError("ArgumentInvalid", "Unknown clouds argument: " + arg);
            return 1;
        }
    }

    if (!inputPath.has_value()) {
        printError("ArgumentMissing", "clouds " + mode + " requires --input <image>");
        return 1;
    }
    const bool temporalMode = mode == "temporal-detect" || mode == "temporal-remove";
    const bool removalMode = mode == "remove" || mode == "temporal-remove";
    if (!removalMode && outputPath.has_value()) {
        printError("ArgumentInvalid", "Cloud detection does not write an image; omit --output");
        return 1;
    }
    if (removalMode && !outputPath.has_value()) {
        printError("ArgumentMissing", "clouds " + mode + " requires --output <image>");
        return 1;
    }
    if (temporalMode && temporalReferences.size() < 2) {
        printError("ArgumentMissing", "clouds " + mode + " requires at least two --reference images");
        return 1;
    }
    const bool scientificBridge = removalMode && photonstack::isFitsPath(*outputPath);
    if (scientificBridge && !photonstack::isFitsPath(*inputPath)) {
        printError(
            "ScientificBridgeUnsupported",
            "Scientific cloud removal requires a FITS input when the output is FITS"
        );
        return 1;
    }

    if (removalMode) requireDistinctOutput(*outputPath, {inputPath}, temporalReferences);
    const photonstack::ImageCodec codec;
    photonstack::ImageReadOptions displayReadOptions;
    displayReadOptions.fits.maskNonFinitePixels = scientificBridge;
    const std::string progressCommand = "clouds " + mode;
    printProgressEvent("clouds", progressCommand, "read-input", 0.04);
    const auto readResult = codec.read(*inputPath, displayReadOptions);
    checkResult(readResult);
    std::optional<photonstack::ImageBuffer> scientificSource;
    if (scientificBridge) {
        auto scientificRead = codec.read(*inputPath, scientificFitsReadOptions());
        checkResult(scientificRead);
        scientificSource = std::move(scientificRead.image);
    }

    const photonstack::CloudRemoval clouds;
    std::vector<photonstack::CloudRemovalResult> temporalDetections;
    if (temporalMode) {
        photonstack::CloudRemovalOptions weakTemporalOptions = options;
        weakTemporalOptions.minBrightnessDelta = std::min(weakTemporalOptions.minBrightnessDelta, 0.015F);
        temporalDetections.reserve(temporalReferences.size());
        for (std::size_t referenceIndex = 0; referenceIndex < temporalReferences.size(); ++referenceIndex) {
            const auto& reference = temporalReferences[referenceIndex];
            const double beforeReference = 0.08 + 0.62 * static_cast<double>(referenceIndex) /
                                                     static_cast<double>(temporalReferences.size());
            printProgressEvent(
                "clouds",
                progressCommand,
                "read-reference",
                beforeReference,
                referenceIndex + 1,
                temporalReferences.size()
            );
            const auto referenceRead = codec.read(reference, displayReadOptions);
            checkResult(referenceRead);
            if (referenceRead.image.width != readResult.image.width || referenceRead.image.height != readResult.image.height ||
                referenceRead.image.channels != readResult.image.channels ||
                referenceRead.image.colorEncoding != readResult.image.colorEncoding) {
                printError(
                    "ImageDimensionMismatch",
                    "Temporal cloud detection requires reference images with matching dimensions, channels, and color encoding"
                );
                return 1;
            }
            auto detection = clouds.detect(referenceRead.image, weakTemporalOptions);
            checkResult(detection);
            temporalDetections.push_back(std::move(detection));
            const double afterReference = 0.08 + 0.62 * static_cast<double>(referenceIndex + 1) /
                                                    static_cast<double>(temporalReferences.size());
            printProgressEvent(
                "clouds",
                progressCommand,
                "detected-reference",
                afterReference,
                referenceIndex + 1,
                temporalReferences.size()
            );
        }
    }
    printProgressEvent("clouds", progressCommand, temporalMode ? "confirm-temporal" : "detect", 0.76);
    auto result = mode == "remove" ? clouds.remove(readResult.image, options)
                                    : mode == "temporal-remove"
                                          ? clouds.removeTemporalFromDetections(readResult.image, temporalDetections, options)
                                          : mode == "temporal-detect"
                                                ? clouds.detectTemporalFromDetections(readResult.image, temporalDetections, options)
                                                : clouds.detect(readResult.image, options);
    checkResult(result);
    printProgressEvent("clouds", progressCommand, removalMode ? "prepare-output" : "detected", 0.88);
    std::size_t bridgedSamples = 0;
    if (removalMode) {
        if (scientificBridge) {
            auto bridgeResult = photonstack::ScientificDisplayBridge().applyCorrections(
                *scientificSource,
                readResult.image,
                result.image
            );
            checkResult(bridgeResult);
            result.image = std::move(bridgeResult.image);
            bridgedSamples = bridgeResult.correctedSamples;
        }
        printProgressEvent("clouds", progressCommand, "write", 0.93);
        const auto writeResult = codec.write(result.image, *outputPath);
        checkResult(writeResult);
        printProgressEvent("clouds", progressCommand, "written", 0.99);
    }

    std::cout << "{\n"
              << "  \"type\": \"complete\",\n"
              << "  \"command\": \"clouds " << jsonEscape(mode) << "\",\n"
              << "  \"valueDomain\": \"" << (scientificBridge ? "scientific-bridge" : "display") << "\",\n"
              << "  \"bridgedSamples\": " << bridgedSamples << ",\n"
              << "  \"width\": " << readResult.image.width << ",\n"
              << "  \"height\": " << readResult.image.height << ",\n"
              << "  \"clouds\": " << result.regions.size() << ",\n"
              << "  \"removedClouds\": " << result.removedRegions << ",\n"
              << "  \"temporalFramesUsed\": " << result.temporalFramesUsed << ",\n"
              << "  \"temporallyConfirmedClouds\": " << result.temporallyConfirmedRegions << ",\n"
              << "  \"items\": [\n";
    for (std::size_t i = 0; i < result.regions.size(); ++i) {
        const auto& region = result.regions[i];
        std::cout << "    {\"confidence\":" << region.confidence << ","
                  << "\"x\":" << region.x << ","
                  << "\"y\":" << region.y << ","
                  << "\"width\":" << region.width << ","
                  << "\"height\":" << region.height << ","
                  << "\"coverage\":" << region.coverage << ","
                  << "\"meanLuminance\":" << region.meanLuminance << ","
                  << "\"backgroundLuminance\":" << region.backgroundLuminance << ","
                  << "\"temporalSupport\":" << region.temporalSupport << ","
                  << "\"mask\":[";
        for (std::size_t maskIndex = 0; maskIndex < region.maskRects.size(); ++maskIndex) {
            const auto& mask = region.maskRects[maskIndex];
            std::cout << "{\"x\":" << mask.x << ","
                      << "\"y\":" << mask.y << ","
                      << "\"width\":" << mask.width << ","
                      << "\"height\":" << mask.height << "}";
            if (maskIndex + 1 < region.maskRects.size()) {
                std::cout << ",";
            }
        }
        std::cout << "]}";
        if (i + 1 < result.regions.size()) {
            std::cout << ",";
        }
        std::cout << "\n";
    }
    std::cout << "  ]";
    if (outputPath.has_value()) {
        std::cout << ",\n  \"output\": \"" << jsonEscape(outputPath->string()) << "\"\n";
    } else {
        std::cout << "\n";
    }
    std::cout << "}\n";
    return 0;
}

} // namespace photonstack::cli
