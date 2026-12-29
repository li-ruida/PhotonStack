#include "ImageCommands.hpp"
#include "CommandOutput.hpp"
#include "ImageCommandSupport.hpp"
#include "photonstack/BackgroundExtractor.hpp"
#include "photonstack/Calibrator.hpp"
#include "photonstack/CalibrationMetadata.hpp"
#include "photonstack/FitsCodec.hpp"
#include "photonstack/FrameNormalizer.hpp"
#include "photonstack/FrameQualityAnalyzer.hpp"
#include "photonstack/Histogram.hpp"
#include "photonstack/MasterFrameBuilder.hpp"
#include "photonstack/Registration.hpp"
#include "photonstack/StarColorCalibrator.hpp"
#include <iostream>
#include <algorithm>
#include <cmath>
#include <utility>

namespace photonstack::cli {

int calibrateImage(const Arguments& args) {
    std::optional<std::filesystem::path> lightPath;
    std::optional<std::filesystem::path> darkPath;
    std::optional<std::filesystem::path> biasPath;
    std::optional<std::filesystem::path> flatPath;
    std::optional<std::filesystem::path> outputPath;
    auto darkBiasState = photonstack::CalibrationBiasState::Unknown;
    auto flatBiasState = photonstack::CalibrationBiasState::Unknown;
    auto readOptions = scientificFitsReadOptions();

    const auto parseBiasState = [](const std::string& value) -> std::optional<photonstack::CalibrationBiasState> {
        if (value == "included") {
            return photonstack::CalibrationBiasState::Included;
        }
        if (value == "removed") {
            return photonstack::CalibrationBiasState::Removed;
        }
        return std::nullopt;
    };

    for (std::size_t i = 0; i < args.size(); ++i) {
        const auto& arg = args[i];
        const Option option(args, i);
        if (arg == "--light") {
            lightPath = option.image();
        } else if (arg == "--dark") {
            darkPath = option.image();
        } else if (arg == "--bias") {
            biasPath = option.image();
        } else if (arg == "--flat") {
            flatPath = option.image();
        } else if (arg == "--dark-bias" || arg == "--flat-bias") {
            if (i + 1 >= args.size()) {
                printError("ArgumentMissing", arg + " requires included or removed");
                return 1;
            }
            const auto state = parseBiasState(args[++i]);
            if (!state.has_value()) {
                printError("ArgumentInvalid", arg + " must be included or removed");
                return 1;
            }
            if (arg == "--dark-bias") {
                darkBiasState = *state;
            } else {
                flatBiasState = *state;
            }
        } else if (arg == "--output") {
            outputPath = option.image();
        } else if (arg.rfind("--raw-", 0) == 0) {
            parseRawDecodeArgument(args, i, readOptions.raw);
        } else {
            printError("ArgumentInvalid", "Unknown calibrate argument: " + arg);
            return 1;
        }
    }

    if (!lightPath.has_value()) {
        printError("ArgumentMissing", "calibrate requires --light <image>");
        return 1;
    }
    if (!outputPath.has_value()) {
        printError("ArgumentMissing", "calibrate requires --output <image>");
        return 1;
    }
    if (!readOptions.raw.linearOutput) {
        printError("ArgumentInvalid", "calibrate requires --raw-linear on");
        return 1;
    }
    if (darkBiasState != photonstack::CalibrationBiasState::Unknown && !darkPath.has_value()) {
        printError("ArgumentInvalid", "--dark-bias requires --dark <image>");
        return 1;
    }
    if (flatBiasState != photonstack::CalibrationBiasState::Unknown && !flatPath.has_value()) {
        printError("ArgumentInvalid", "--flat-bias requires --flat <image>");
        return 1;
    }
    if (darkPath.has_value() && biasPath.has_value() &&
        darkBiasState == photonstack::CalibrationBiasState::Unknown) {
        printError(
            "ArgumentMissing",
            "calibrate with both --dark and --bias requires --dark-bias included|removed"
        );
        return 1;
    }
    if (flatPath.has_value() && biasPath.has_value() &&
        flatBiasState == photonstack::CalibrationBiasState::Unknown) {
        printError(
            "ArgumentMissing",
            "calibrate with both --flat and --bias requires --flat-bias included|removed"
        );
        return 1;
    }
    if (flatPath.has_value() && !biasPath.has_value() &&
        flatBiasState == photonstack::CalibrationBiasState::Included) {
        printError("ArgumentMissing", "--flat-bias included requires --bias <image>");
        return 1;
    }

    if (photonstack::isFitsPath(*lightPath)) {
        try {
            if (photonstack::inspectCalibrationAcquisition(*lightPath).text.contains("calibration")) {
                printError("AlreadyCalibrated", "This sensor frame is already calibrated; send it directly to registration and stacking");
                return 1;
            }
        } catch (const std::exception& error) {
            printError("InputInvalid", error.what());
            return 1;
        }
    }

    requireDistinctOutput(*outputPath, {lightPath, darkPath, biasPath, flatPath});
    const photonstack::ImageCodec codec;
    const auto lightRead = codec.read(*lightPath, readOptions);
    checkResult(lightRead);

    photonstack::ImageBuffer dark;
    photonstack::ImageBuffer bias;
    photonstack::ImageBuffer flat;
    photonstack::CalibrationOptions options;
    options.darkBiasState = darkBiasState;
    options.flatBiasState = flatBiasState;
    options.clampNegativeValues = false;

    if (darkPath.has_value()) {
        const auto read = codec.read(*darkPath, readOptions);
        checkResult(read);
        dark = std::move(read.image);
        options.dark = &dark;
    }
    if (biasPath.has_value()) {
        const auto read = codec.read(*biasPath, readOptions);
        checkResult(read);
        bias = std::move(read.image);
        options.bias = &bias;
    }
    if (flatPath.has_value()) {
        const auto read = codec.read(*flatPath, readOptions);
        checkResult(read);
        flat = std::move(read.image);
        options.flat = &flat;
    }

    const photonstack::Calibrator calibrator;
    const auto result = calibrator.calibrate(lightRead.image, options);
    checkResult(result);

    const auto writeResult = codec.write(result.image, *outputPath);
    checkResult(writeResult);

    std::cout << "{\n"
              << "  \"type\": \"complete\",\n"
              << "  \"command\": \"calibrate\",\n"
              << "  \"fitsValues\": \"scientific\",\n"
              << "  \"negativeValues\": \"preserve\",\n"
              << "  \"darkBiasState\": \"" << photonstack::calibrationBiasStateName(darkBiasState) << "\",\n"
              << "  \"flatBiasState\": \"" << photonstack::calibrationBiasStateName(flatBiasState) << "\",\n"
              << "  \"biasSubtractedFromLight\": "
              << (result.subtractedBiasFromLight ? "true" : "false") << ",\n"
              << "  \"biasSubtractedFromFlat\": "
              << (result.subtractedBiasFromFlat ? "true" : "false") << ",\n"
              << "  \"rawWhiteBalance\": \"" << rawWhiteBalanceName(readOptions.raw.whiteBalanceMode) << "\",\n"
              << "  \"rawTemperature\": " << readOptions.raw.manualWhiteBalanceTemperature << ",\n"
              << "  \"rawTint\": " << readOptions.raw.manualWhiteBalanceTint << ",\n"
              << "  \"rawExposureBias\": " << readOptions.raw.exposureBias << ",\n"
              << "  \"rawBlackLevel\": \"" << rawBlackLevelName(readOptions.raw.blackLevelMode) << "\",\n"
              << "  \"rawBlackValue\": " << readOptions.raw.manualBlackLevel << ",\n"
              << "  \"rawDemosaic\": \"" << rawDemosaicName(readOptions.raw.demosaicQuality) << "\",\n"
              << "  \"output\": \"" << jsonEscape(outputPath->string()) << "\"\n"
              << "}\n";
    return 0;
}

int extractBackground(const Arguments& args) {
    std::optional<std::filesystem::path> inputPath;
    std::optional<std::filesystem::path> outputPath;
    photonstack::BackgroundExtractionOptions options;
    photonstack::BackgroundGridOptions gridOptions;
    photonstack::BackgroundPolynomialOptions polynomialOptions;
    std::string model = "global";
    bool explicitDegree = false;

    for (std::size_t i = 0; i < args.size(); ++i) {
        const auto& arg = args[i];
        const Option option(args, i);
        if (arg == "--input") {
            inputPath = option.image();
        } else if (arg == "--output") {
            outputPath = option.image();
        } else if (arg == "--model") {
            model = option.value("global, grid or polynomial");
            if (model != "global" && model != "grid" && model != "polynomial") {
                printError("ArgumentInvalid", "--model must be global, grid or polynomial");
                return 1;
            }
        } else if (arg == "--mode") {
            const auto mode = option.value("subtract or divide");
            if (mode == "subtract") {
                options.mode = photonstack::BackgroundMode::Subtract;
            } else if (mode == "divide") {
                options.mode = photonstack::BackgroundMode::Divide;
            } else {
                printError("ArgumentInvalid", "--mode must be subtract or divide");
                return 1;
            }
        } else if (arg == "--strength") {
            options.strength = option.number("a number between 0 and 1");
        } else if (arg == "--preserve-brightness") {
            options.preserveBrightness = option.onOff();
        } else if (arg == "--protect-bright-targets") {
            gridOptions.protectBrightTargets = option.onOff();
        } else if (arg == "--polynomial-degree") {
            if (i + 1 >= args.size()) { printError("ArgumentMissing", "--polynomial-degree requires an integer in [1,4]"); return 1; }
            try { polynomialOptions.degree = parseUnsignedInteger<std::uint32_t>(args[++i]); }
            catch (...) { polynomialOptions.degree = 0; }
            if (polynomialOptions.degree<1 || polynomialOptions.degree>4) {
                printError("ArgumentInvalid", "--polynomial-degree requires an integer in [1,4]"); return 1;
            }
            explicitDegree = true;
        } else if (arg == "--exclude-ellipse") {
            if (i + 1 >= args.size()) { printError("ArgumentMissing", "--exclude-ellipse requires x,y,major,minor,angle"); return 1; }
            std::string value = args[++i];
            std::vector<float> parts;
            try {
                std::size_t begin=0;
                while (true) {
                    auto comma=value.find(',',begin);
                    parts.push_back(parseFiniteFloat(value.substr(begin,comma==std::string::npos?comma:comma-begin)));
                    if(comma==std::string::npos) break;
                    begin=comma+1;
                }
            } catch (...) { parts.clear(); }
            if(parts.size()!=5 || parts[2]<=0 || parts[3]<=0) { printError("ArgumentInvalid", "--exclude-ellipse requires five finite values and positive semiaxes"); return 1; }
            polynomialOptions.exclusions.push_back({parts[0],parts[1],parts[2],parts[3],parts[4]});
        } else if (arg == "--grid-x") {
            if (i + 1 >= args.size()) {
                printError("ArgumentMissing", "--grid-x requires a positive integer");
                return 1;
            }
            try {
                gridOptions.columns = parseUnsignedInteger<std::uint32_t>(args[++i]);
                polynomialOptions.columns = gridOptions.columns;
            } catch (const std::exception&) {
                printError("ArgumentInvalid", "--grid-x must be a positive integer");
                return 1;
            }
        } else if (arg == "--grid-y") {
            if (i + 1 >= args.size()) {
                printError("ArgumentMissing", "--grid-y requires a positive integer");
                return 1;
            }
            try {
                gridOptions.rows = parseUnsignedInteger<std::uint32_t>(args[++i]);
                polynomialOptions.rows = gridOptions.rows;
            } catch (const std::exception&) {
                printError("ArgumentInvalid", "--grid-y must be a positive integer");
                return 1;
            }
        } else {
            printError("ArgumentInvalid", "Unknown background argument: " + arg);
            return 1;
        }
    }

    if (!inputPath.has_value()) {
        printError("ArgumentMissing", "background requires --input <image>");
        return 1;
    }
    if (!outputPath.has_value()) {
        printError("ArgumentMissing", "background requires --output <image>");
        return 1;
    }

    if (!polynomialOptions.exclusions.empty() && model != "polynomial") { printError("ArgumentInvalid", "Exclusion ellipses require the polynomial model"); return 1; }
    if (explicitDegree && model != "polynomial") { printError("ArgumentInvalid", "--polynomial-degree requires the polynomial model"); return 1; }
    const bool scientificOutput = photonstack::isFitsPath(*outputPath);
    options.clampOutput = !scientificOutput;
    requireDistinctOutput(*outputPath, {inputPath});
    const photonstack::ImageCodec codec;
    const auto readResult = codec.read(*inputPath, scientificFitsReadOptions());
    checkResult(readResult);

    const photonstack::BackgroundExtractor extractor;
    gridOptions.extraction = options;
    polynomialOptions.extraction = options;
    const auto result = model == "polynomial" ? extractor.extractPolynomial(readResult.image, polynomialOptions) : model == "grid" ? extractor.extractGrid(readResult.image, gridOptions)
                                        : extractor.extractGlobal(readResult.image, options);
    checkResult(result);

    const auto writeResult = codec.write(result.image, *outputPath);
    checkResult(writeResult);

    std::cout << "{\n"
              << "  \"type\": \"complete\",\n"
              << "  \"command\": \"background\",\n"
              << "  \"model\": \"" << jsonEscape(model) << "\",\n"
              << "  \"mode\": \"" << (options.mode == photonstack::BackgroundMode::Divide ? "divide" : "subtract") << "\",\n"
              << "  \"strength\": " << options.strength << ",\n"
              << "  \"preserveBrightness\": " << (options.preserveBrightness ? "true" : "false") << ",\n"
              << "  \"protectBrightTargets\": " << (gridOptions.protectBrightTargets ? "true" : "false") << ",\n"
              << "  \"backgroundEstimator\": \""
              << (model == "polynomial" ? (polynomialOptions.degree==2 ? "robust-quadratic" : "robust-polynomial") : model == "grid" ? (gridOptions.protectBrightTargets ? "lower-quartile" : "median") : "global-median")
              << "\",\n"
              << "  \"polynomialDegree\": " << (model == "polynomial" ? polynomialOptions.degree : 0) << ",\n"
              << "  \"sampledGridCells\": " << result.sampledGridCells << ",\n"
              << "  \"filledGridCells\": " << result.filledGridCells << ",\n"
              << "  \"divideNormalization\": \""
              << (options.mode == photonstack::BackgroundMode::Divide
                      ? (options.preserveBrightness ? "global-background" : "unity")
                      : "not-applicable")
              << "\",\n"
              << "  \"fitsValues\": \"scientific\",\n"
              << "  \"clampOutput\": " << (options.clampOutput ? "true" : "false") << ",\n"
              << "  \"background\": " << result.background << ",\n"
              << "  \"output\": \"" << jsonEscape(outputPath->string()) << "\"\n"
              << "}\n";
    return 0;
}

int printHistogram(const Arguments& args) {
    std::optional<std::filesystem::path> inputPath;
    photonstack::HistogramOptions options;

    for (std::size_t i = 0; i < args.size(); ++i) {
        const auto& arg = args[i];
        const Option option(args, i);
        if (arg == "--input") {
            inputPath = option.image();
        } else if (arg == "--bins") {
            options.bins = option.integer<std::size_t>();
        } else {
            printError("ArgumentInvalid", "Unknown histogram argument: " + arg);
            return 1;
        }
    }

    if (!inputPath.has_value()) {
        printError("ArgumentMissing", "histogram requires --input <image>");
        return 1;
    }

    photonstack::ImageReadOptions readOptions;
    readOptions.raw.linearOutput = false;
    readOptions.fits.maskNonFinitePixels = true;
    const photonstack::ImageCodec codec;
    const auto readResult = codec.read(*inputPath, readOptions);
    checkResult(readResult);

    const photonstack::Histogram histogram;
    const auto result = histogram.luminance(readResult.image, options);
    checkResult(result);

    std::cout << "{\n"
              << "  \"type\": \"complete\",\n"
              << "  \"command\": \"histogram\",\n"
              << "  \"minimum\": " << result.minimum << ",\n"
              << "  \"maximum\": " << result.maximum << ",\n"
              << "  \"mean\": " << result.mean << ",\n"
              << "  \"bins\": [";
    for (std::size_t i = 0; i < result.bins.size(); ++i) {
        if (i > 0) {
            std::cout << ", ";
        }
        std::cout << result.bins[i];
    }
    std::cout << "]\n"
              << "}\n";
    return 0;
}

int analyzeQuality(const Arguments& args) {
    std::optional<std::filesystem::path> inputPath;
    photonstack::FrameQualityOptions options;

    for (std::size_t i = 0; i < args.size(); ++i) {
        const auto& arg = args[i];
        const Option option(args, i);
        if (arg == "--input") {
            inputPath = option.image();
        } else if (arg == "--sigma-threshold") {
            options.starDetection.sigmaThreshold = option.number("a positive number");
        } else if (arg == "--min-peak") {
            options.starDetection.minPeak = option.number("a positive number");
        } else {
            printError("ArgumentInvalid", "Unknown quality argument: " + arg);
            return 1;
        }
    }

    if (!inputPath.has_value()) {
        printError("ArgumentMissing", "quality requires --input <image>");
        return 1;
    }

    photonstack::ImageReadOptions readOptions;
    readOptions.raw.linearOutput = false;
    readOptions.fits.maskNonFinitePixels = true;
    const photonstack::ImageCodec codec;
    const auto readResult = codec.read(*inputPath, readOptions);
    checkResult(readResult);

    const photonstack::FrameQualityAnalyzer analyzer;
    const auto result = analyzer.analyze(readResult.image, options);
    checkResult(result);

    std::cout << "{\n"
              << "  \"type\": \"complete\",\n"
              << "  \"command\": \"quality\",\n"
              << "  \"valueDomain\": \"normalized-quality\",\n"
              << "  \"score\": " << result.score << ",\n"
              << "  \"starCount\": " << result.starCount << ",\n"
              << "  \"medianFwhm\": " << result.medianFwhm << ",\n"
              << "  \"medianEccentricity\": " << result.medianEccentricity << ",\n"
              << "  \"background\": " << result.background << ",\n"
              << "  \"noise\": " << result.noise << ",\n"
              << "  \"saturatedFraction\": " << result.saturatedFraction << "\n"
              << "}\n";
    return 0;
}

int normalizeImage(const Arguments& args) {
    std::optional<std::filesystem::path> inputPath;
    std::optional<std::filesystem::path> referencePath;
    std::optional<std::filesystem::path> outputPath;
    photonstack::FrameNormalizationOptions options;
    photonstack::LocalNormalizationOptions localOptions;
    std::string model = "global";

    for (std::size_t i = 0; i < args.size(); ++i) {
        const auto& arg = args[i];
        const Option option(args, i);
        if (arg == "--input") {
            inputPath = option.image();
        } else if (arg == "--reference") {
            referencePath = option.image();
        } else if (arg == "--output") {
            outputPath = option.image();
        } else if (arg == "--target-background") {
            options.targetBackground = option.number();
        } else if (arg == "--target-scale") {
            options.targetScale = option.number();
        } else if (arg == "--model") {
            model = option.value("global or local");
            if (model != "global" && model != "local") {
                printError("ArgumentInvalid", "--model must be global or local");
                return 1;
            }
        } else if (arg == "--grid-x") {
            localOptions.columns = option.integer();
        } else if (arg == "--grid-y") {
            localOptions.rows = option.integer();
        } else {
            printError("ArgumentInvalid", "Unknown normalize argument: " + arg);
            return 1;
        }
    }

    if (!inputPath.has_value()) {
        printError("ArgumentMissing", "normalize requires --input <image>");
        return 1;
    }
    if (!outputPath.has_value()) {
        printError("ArgumentMissing", "normalize requires --output <image>");
        return 1;
    }

    const bool scientificOutput = photonstack::isFitsPath(*outputPath);
    options.clampOutput = !scientificOutput;
    const auto readOptions = scientificFitsReadOptions();
    requireDistinctOutput(*outputPath, {inputPath, referencePath});
    const photonstack::ImageCodec codec;
    const auto inputRead = codec.read(*inputPath, readOptions);
    checkResult(inputRead);

    const photonstack::FrameNormalizer normalizer;
    photonstack::FrameNormalizationResult result;
    localOptions.normalization = options;
    if (referencePath.has_value()) {
        const auto referenceRead = codec.read(*referencePath, readOptions);
        checkResult(referenceRead);
        result = model == "local" ? normalizer.matchReferenceLocal(inputRead.image, referenceRead.image, localOptions)
                                  : normalizer.matchReference(inputRead.image, referenceRead.image, options);
    } else if (model == "local") {
        printError("ArgumentMissing", "normalize --model local requires --reference <image>");
        return 1;
    } else {
        result = normalizer.normalize(inputRead.image, options);
    }
    checkResult(result);

    const auto writeResult = codec.write(result.image, *outputPath);
    checkResult(writeResult);

    std::cout << "{\n"
              << "  \"type\": \"complete\",\n"
              << "  \"command\": \"normalize\",\n"
              << "  \"model\": \"" << jsonEscape(model) << "\",\n"
              << "  \"fitsValues\": \"scientific\",\n"
              << "  \"clampOutput\": " << (options.clampOutput ? "true" : "false") << ",\n"
              << "  \"inputBackground\": " << result.inputBackground << ",\n"
              << "  \"outputBackground\": " << result.outputBackground << ",\n"
              << "  \"scale\": " << result.scale << ",\n"
              << "  \"output\": \"" << jsonEscape(outputPath->string()) << "\"\n"
              << "}\n";
    return 0;
}

int calibrateStarColors(const Arguments& args) {
    std::optional<std::filesystem::path> inputPath, referencePath;
    photonstack::StarColorCalibrationOptions options;
    bool flipY = false;
    for (std::size_t i = 0; i < args.size(); ++i) {
        const auto& arg = args[i];
        const Option option(args, i);
        if (arg == "--reference-flip-y") {
            flipY = option.onOff();
            continue;
        }
        const auto value = option.value();
        if (arg == "--input") inputPath = value;
        else if (arg == "--reference") referencePath = value;
        else if (arg == "--input-saturation" || arg == "--reference-saturation") {
            float limit;
            try { limit = parseFiniteFloat(value); }
            catch (...) { printError("ArgumentInvalid", arg + " requires a finite positive number"); return 1; }
            if (!(limit > 0)) { printError("ArgumentInvalid", arg + " requires a finite positive number"); return 1; }
            if (arg == "--input-saturation") options.inputSaturation = limit;
            else options.referenceSaturation = limit;
        } else { printError("ArgumentInvalid", "Unknown color-calibrate argument: " + arg); return 1; }
    }
    if (!inputPath || !referencePath || !photonstack::isFitsPath(*inputPath) || !photonstack::isFitsPath(*referencePath)) {
        printError("ArgumentInvalid", "color-calibrate requires --input <linear RGB FITS> --reference <linear RGB FITS>");
        return 1;
    }
    const photonstack::ImageCodec codec;
    // FITS decoding expands a mono plane to RGBA, so inspect the source channel
    // count before decoding; buffer.channels alone cannot identify CFA/mono data.
    for (const auto& path : {*inputPath, *referencePath}) {
        const auto info = photonstack::FitsCodec().inspect(path);
        checkResult(info);
        if (info.metadata.channels < 3) {
            printError("ImageBufferInvalid", "Color calibration requires linear RGB, not CFA or grayscale"); return 1;
        }
    }
    const auto input = codec.read(*inputPath, scientificFitsReadOptions());
    checkResult(input);
    auto reference = codec.read(*referencePath, scientificFitsReadOptions());
    checkResult(reference);
    // FITS has no universal stretch-state marker: the caller must supply linear masters.
    if (input.image.channels < 3 || reference.image.channels < 3 ||
        input.image.colorEncoding != photonstack::ColorEncoding::Linear ||
        reference.image.colorEncoding != photonstack::ColorEncoding::Linear) {
        printError("ImageBufferInvalid", "Color calibration requires linear RGB, not CFA or grayscale"); return 1;
    }
    if (flipY) {
        const auto stride = static_cast<std::size_t>(reference.image.width) * reference.image.channels;
        for (std::size_t y = 0; y < reference.image.height / 2; ++y)
            for (std::size_t x = 0; x < stride; ++x)
                std::swap(reference.image.pixels[y * stride + x],
                          reference.image.pixels[(reference.image.height - 1 - y) * stride + x]);
    }
    photonstack::RegistrationOptions registrationOptions;
    registrationOptions.starDetection.minPeak = 0;
    registrationOptions.starDetection.sigmaThreshold = 6;
    registrationOptions.starDetection.maxStars = 2000;
    registrationOptions.starDetection.border = 17;
    registrationOptions.minimumMatches = 24;
    registrationOptions.similarityFallbackToTranslation = false;
    registrationOptions.refineSimilarityCentroids = true;
    const auto registered = photonstack::Registration().estimateSimilarity(reference.image, input.image, registrationOptions);
    checkResult(registered);
    if (!registered.usedCentroidRefinement) {
        printError("ColorCalibrationRegistrationFailed", "Reference requires reliable native star centroid matches"); return 1;
    }
    std::vector<photonstack::StarColorPair> pairs;
    const auto& a = registered.affine;
    for (const auto& p : registered.centroidRefinementPairs) {
        const double dx = a.a * p[2] + a.b * p[3] + a.dx - p[0];
        const double dy = a.c * p[2] + a.d * p[3] + a.dy - p[1];
        if (std::hypot(dx, dy) <= .75) pairs.push_back({p[2], p[3], p[0], p[1]});
    }
    const auto result = photonstack::StarColorCalibrator().estimate(input.image, reference.image, pairs, options);
    checkResult(result);
    auto rgb = [](const auto& v) { std::cout << '[' << v[0] << ", " << v[1] << ", " << v[2] << ']'; };
    std::cout << "{\n  \"type\": \"complete\",\n  \"command\": \"color-calibrate\",\n"
              << "  \"method\": \"reference-relative-native-aperture\",\n"
              << "  \"referenceFlipY\": " << (flipY ? "true" : "false") << ",\n"
              << "  \"registrationRms\": " << registered.centroidRefinementRms << ",\n"
              << "  \"matchedStars\": " << pairs.size() << ",\n"
              << "  \"trainingStars\": " << result.trainingStars << ",\n"
              << "  \"validationStars\": " << result.validationStars << ",\n"
              << "  \"rejectedStars\": " << result.rejectedStars << ",\n  \"gains\": ";
    rgb(result.gains);
    std::cout << ",\n  \"validationMedianLogError\": "; rgb(result.validationMedianLogError);
    std::cout << ",\n  \"validationP90AbsoluteLogError\": "; rgb(result.validationP90AbsoluteLogError);
    std::cout << "\n}\n";
    return 0;
}

int buildMasterFrame(const Arguments& args) {
    std::optional<std::filesystem::path> outputPath;
    photonstack::MasterFrameOptions options;
    std::vector<std::filesystem::path> inputFiles;

    for (std::size_t i = 0; i < args.size(); ++i) {
        const auto& arg = args[i];
        const Option option(args, i);
        if (arg == "--output") {
            outputPath = option.image();
        } else if (arg == "--method") {
            const auto method = option.value("median or average");
            if (method == "median") {
                options.method = photonstack::MasterFrameMethod::Median;
            } else if (method == "average") {
                options.method = photonstack::MasterFrameMethod::Average;
            } else {
                printError("ArgumentInvalid", "--method must be median or average");
                return 1;
            }
        } else if (arg.rfind("--raw-", 0) == 0) {
            parseRawDecodeArgument(args, i, options.raw);
        } else {
            inputFiles.emplace_back(arg);
        }
    }

    if (!outputPath.has_value()) {
        printError("ArgumentMissing", "master requires --output <image>");
        return 1;
    }
    if (inputFiles.empty()) {
        printError("InputMissing", "master requires at least one input image");
        return 1;
    }
    if (!options.raw.linearOutput) {
        printError("ArgumentInvalid", "master requires --raw-linear on");
        return 1;
    }

    requireDistinctOutput(*outputPath, {}, inputFiles);
    const photonstack::MasterFrameBuilder builder;
    const auto result = builder.build(inputFiles, options);
    checkResult(result);

    const photonstack::ImageCodec codec;
    const auto writeResult = codec.write(result.image, *outputPath);
    checkResult(writeResult);

    std::cout << "{\n"
              << "  \"type\": \"complete\",\n"
              << "  \"command\": \"master\",\n"
              << "  \"fitsValues\": \"scientific\",\n"
              << "  \"rawWhiteBalance\": \"" << rawWhiteBalanceName(options.raw.whiteBalanceMode) << "\",\n"
              << "  \"rawTemperature\": " << options.raw.manualWhiteBalanceTemperature << ",\n"
              << "  \"rawTint\": " << options.raw.manualWhiteBalanceTint << ",\n"
              << "  \"rawExposureBias\": " << options.raw.exposureBias << ",\n"
              << "  \"rawBlackLevel\": \"" << rawBlackLevelName(options.raw.blackLevelMode) << "\",\n"
              << "  \"rawBlackValue\": " << options.raw.manualBlackLevel << ",\n"
              << "  \"rawDemosaic\": \"" << rawDemosaicName(options.raw.demosaicQuality) << "\",\n"
              << "  \"frames\": " << inputFiles.size() << ",\n"
              << "  \"output\": \"" << jsonEscape(outputPath->string()) << "\"\n"
              << "}\n";
    return 0;
}

} // namespace photonstack::cli
