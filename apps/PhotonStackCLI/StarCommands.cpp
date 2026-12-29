#include "ImageCommands.hpp"
#include "photonstack/FitsCodec.hpp"
#include "CommandOutput.hpp"
#include "ImageCommandSupport.hpp"
#include "photonstack/ComaReducer.hpp"
#include "photonstack/StarDetector.hpp"
#include "photonstack/StarMask.hpp"
#include "photonstack/StarReducer.hpp"
#include <iostream>
#include <utility>

namespace photonstack::cli {

int detectStars(const Arguments& args) {
    if (args.empty()) {
        printError("ArgumentInvalid", "Usage: photonstack stars detect --input <image> [--sigma-threshold 3.0] [--min-peak 0.05] [--max-stars 50000] [--summary-only]");
        return 1;
    }

    std::optional<std::filesystem::path> inputPath;
    photonstack::StarDetectionOptions options;
    options.maxStars = 50000;
    bool summaryOnly = false;

    for (std::size_t i = 0; i < args.size(); ++i) {
        const auto& arg = args[i];
        const Option option(args, i);
        if (arg == "--input") {
            inputPath = option.image();
        } else if (arg == "--sigma-threshold") {
            options.sigmaThreshold = option.number("a positive number");
        } else if (arg == "--min-peak") {
            options.minPeak = option.number("a positive number");
        } else if (arg == "--max-stars") {
            if (i + 1 >= args.size()) {
                printError("ArgumentMissing", "--max-stars requires a positive integer");
                return 1;
            }
            try {
                options.maxStars = parseUnsignedInteger<std::size_t>(args[++i]);
                if (options.maxStars == 0) {
                    throw std::invalid_argument("zero max-stars");
                }
            } catch (const std::exception&) {
                printError("ArgumentInvalid", "--max-stars must be a positive integer");
                return 1;
            }
        } else if (arg == "--summary-only") {
            summaryOnly = true;
        } else {
            printError("ArgumentInvalid", "Unknown stars detect argument: " + arg);
            return 1;
        }
    }

    if (!inputPath.has_value()) {
        printError("ArgumentMissing", "stars detect requires --input <image>");
        return 1;
    }

    photonstack::ImageReadOptions readOptions;
    readOptions.raw.linearOutput = false;
    readOptions.fits.maskNonFinitePixels = true;
    const photonstack::ImageCodec codec;
    const auto readResult = codec.read(*inputPath, readOptions);
    checkResult(readResult);

    const photonstack::StarDetector detector;
    const auto detectionResult = detector.detect(readResult.image, options);
    checkResult(detectionResult);

    std::cout << "{\n"
              << "  \"type\": \"complete\",\n"
              << "  \"command\": \"stars detect\",\n"
              << "  \"valueDomain\": \"display\",\n"
              << "  \"count\": " << detectionResult.stars.size() << ",\n"
              << "  \"limited\": " << (detectionResult.stars.size() >= options.maxStars ? "true" : "false");
    if (summaryOnly) {
        std::cout << "\n}\n";
        return 0;
    }
    std::cout << ",\n  \"stars\": [\n";
    for (std::size_t i = 0; i < detectionResult.stars.size(); ++i) {
        const auto& star = detectionResult.stars[i];
        std::cout << "    {\"x\": " << star.x << ", \"y\": " << star.y << ", \"flux\": " << star.flux
                  << ", \"peak\": " << star.peak << ", \"fwhm\": " << star.fwhm
                  << ", \"eccentricity\": " << star.eccentricity << "}";
        if (i + 1 < detectionResult.stars.size()) {
            std::cout << ',';
        }
        std::cout << '\n';
    }
    std::cout << "  ]\n"
              << "}\n";
    return 0;
}

int createStarMask(const Arguments& args) {
    std::optional<std::filesystem::path> inputPath;
    std::optional<std::filesystem::path> outputPath;
    photonstack::StarMaskOptions options;
    options.detection.maxStars = 50000;
    bool fitsDisplayInput = false;

    for (std::size_t i = 0; i < args.size(); ++i) {
        const auto& arg = args[i];
        const Option option(args, i);
        if (arg == "--input") {
            inputPath = option.image();
        } else if (arg == "--output") {
            outputPath = option.image();
        } else if (arg == "--radius") {
            options.radius = option.integer();
        } else if (arg == "--fits-display-input") {
            fitsDisplayInput = true;
        } else if (arg == "--layered") {
            options.layered = true;
        } else if (arg == "--large-radius") {
            options.largeRadius = option.integer();
        } else if (arg == "--sigma-threshold") {
            options.detection.sigmaThreshold = option.number("a positive number");
        } else if (arg == "--min-peak") {
            options.detection.minPeak = option.number("a positive number");
        } else if (arg == "--max-stars") {
            if (i + 1 >= args.size()) {
                printError("ArgumentMissing", "--max-stars requires a positive integer");
                return 1;
            }
            try {
                options.detection.maxStars = parseUnsignedInteger<std::size_t>(args[++i]);
                if (options.detection.maxStars == 0) {
                    throw std::invalid_argument("zero max-stars");
                }
            } catch (const std::exception&) {
                printError("ArgumentInvalid", "--max-stars must be a positive integer");
                return 1;
            }
        } else {
            printError("ArgumentInvalid", "Unknown stars mask argument: " + arg);
            return 1;
        }
    }

    if (!inputPath.has_value()) {
        printError("ArgumentMissing", "stars mask requires --input <image>");
        return 1;
    }
    if (!outputPath.has_value()) {
        printError("ArgumentMissing", "stars mask requires --output <image>");
        return 1;
    }

    if (fitsDisplayInput && !photonstack::isFitsPath(*inputPath)) {
        printError("ArgumentInvalid", "--fits-display-input requires a linear FITS image");
        return 1;
    }
    photonstack::ImageReadOptions readOptions;
    readOptions.raw.linearOutput = false;
    readOptions.fits.maskNonFinitePixels = true;
    requireDistinctOutput(*outputPath, {inputPath});
    const photonstack::ImageCodec codec;
    auto readResult = codec.read(*inputPath, readOptions);
    checkResult(readResult);

    const photonstack::StarMask starMask;
    const auto maskResult = fitsDisplayInput ? starMask.createFromDisplayFits(std::move(readResult.image), options)
                                             : starMask.create(readResult.image, options);
    checkResult(maskResult);

    const auto writeResult = codec.write(maskResult.mask, *outputPath);
    checkResult(writeResult);

    std::cout << "{\n"
              << "  \"type\": \"complete\",\n"
              << "  \"command\": \"stars mask\",\n"
              << "  \"valueDomain\": \"display-mask\",\n"
              << "  \"stars\": " << maskResult.stars << ",\n"
              << "  \"largeStars\": " << maskResult.largeStars << ",\n"
              << "  \"output\": \"" << jsonEscape(outputPath->string()) << "\"\n"
              << "}\n";
    return 0;
}

int reduceStars(const Arguments& args) {
    std::optional<std::filesystem::path> inputPath;
    std::optional<std::filesystem::path> outputPath;
    photonstack::StarReductionOptions options;

    for (std::size_t i = 0; i < args.size(); ++i) {
        const auto& arg = args[i];
        const Option option(args, i);
        if (arg == "--input") {
            inputPath = option.image();
        } else if (arg == "--output") {
            outputPath = option.image();
        } else if (arg == "--amount") {
            options.amount = option.number("a number between 0 and 1");
        } else if (arg == "--radius") {
            options.radius = option.integer();
        } else if (arg == "--profile-aware") {
            options.profileAware = true;
            options.mask.layered = true;
        } else if (arg == "--edge-aware") {
            options.edgeAware = option.onOff();
        } else if (arg == "--large-radius") {
            if (i + 1 >= args.size()) {
                printError("ArgumentMissing", "--large-radius requires a positive integer");
                return 1;
            }
            try {
                options.mask.largeRadius = parseUnsignedInteger<std::uint32_t>(args[++i]);
                options.mask.layered = true;
            } catch (const std::exception&) {
                printError("ArgumentInvalid", "--large-radius must be a positive integer");
                return 1;
            }
        } else if (arg == "--sigma-threshold") {
            options.mask.detection.sigmaThreshold = option.number("a positive number");
        } else if (arg == "--min-peak") {
            options.mask.detection.minPeak = option.number("a positive number");
        } else if (arg == "--max-stars") {
            if (i + 1 >= args.size()) { printError("ArgumentMissing", "--max-stars requires a count"); return 1; }
            try { options.mask.detection.maxStars = parseUnsignedInteger<std::size_t>(args[++i]); }
            catch (const std::exception&) { printError("ArgumentInvalid", "Invalid star count"); return 1; }
        } else {
            printError("ArgumentInvalid", "Unknown stars reduce argument: " + arg);
            return 1;
        }
    }

    if (!inputPath.has_value()) {
        printError("ArgumentMissing", "stars reduce requires --input <image>");
        return 1;
    }
    if (!outputPath.has_value()) {
        printError("ArgumentMissing", "stars reduce requires --output <image>");
        return 1;
    }

    photonstack::ImageReadOptions detectionReadOptions;
    detectionReadOptions.raw.linearOutput = false;
    detectionReadOptions.fits.maskNonFinitePixels = true;
    requireDistinctOutput(*outputPath, {inputPath});
    const photonstack::ImageCodec codec;
    const auto detectionRead = codec.read(*inputPath, detectionReadOptions);
    checkResult(detectionRead);
    const auto sourceRead = codec.read(*inputPath, scientificFitsReadOptions());
    checkResult(sourceRead);

    const photonstack::StarReducer reducer;
    const auto reductionResult = reducer.reduceUsingDetectionImage(sourceRead.image, detectionRead.image, options);
    checkResult(reductionResult);

    const auto writeResult = codec.write(reductionResult.image, *outputPath);
    checkResult(writeResult);

    std::cout << "{\n"
              << "  \"type\": \"complete\",\n"
              << "  \"command\": \"stars reduce\",\n"
              << "  \"stars\": " << reductionResult.stars << ",\n"
              << "  \"edgeAware\": " << (options.edgeAware ? "true" : "false") << ",\n"
              << "  \"fitsValues\": \"scientific\",\n"
              << "  \"detectionDomain\": \"display\",\n"
              << "  \"output\": \"" << jsonEscape(outputPath->string()) << "\"\n"
              << "}\n";
    return 0;
}

int reduceComa(const Arguments& args) {
    std::optional<std::filesystem::path> inputPath;
    std::optional<std::filesystem::path> outputPath;
    photonstack::ComaReductionOptions options;
    options.detection.maxStars = 8000;

    for (std::size_t i = 0; i < args.size(); ++i) {
        const auto& arg = args[i];
        const Option option(args, i);
        if (arg == "--input") {
            inputPath = option.image();
        } else if (arg == "--output") {
            outputPath = option.image();
        } else if (arg == "--amount") {
            options.amount = option.number();
        } else if (arg == "--radius") {
            options.radius = option.integer();
        } else if (arg == "--eccentricity") {
            options.eccentricityThreshold = option.number();
        } else if (arg == "--edge-aware") {
            options.edgeAware = option.onOff();
        } else if (arg == "--highlight-protection") {
            options.highlightProtection = option.number();
        } else if (arg == "--sigma-threshold") {
            options.detection.sigmaThreshold = option.number();
        } else if (arg == "--min-peak") {
            options.detection.minPeak = option.number();
        } else if (arg == "--max-stars") {
            options.detection.maxStars = option.integer<std::size_t>();
        } else {
            printError("ArgumentInvalid", "Unknown stars coma argument: " + arg);
            return 1;
        }
    }

    if (!inputPath.has_value()) {
        printError("ArgumentMissing", "stars coma requires --input <image>");
        return 1;
    }
    if (!outputPath.has_value()) {
        printError("ArgumentMissing", "stars coma requires --output <image>");
        return 1;
    }

    photonstack::ImageReadOptions detectionReadOptions;
    detectionReadOptions.raw.linearOutput = false;
    detectionReadOptions.fits.maskNonFinitePixels = true;
    requireDistinctOutput(*outputPath, {inputPath});
    const photonstack::ImageCodec codec;
    const auto detectionRead = codec.read(*inputPath, detectionReadOptions);
    checkResult(detectionRead);
    const auto sourceRead = codec.read(*inputPath, scientificFitsReadOptions());
    checkResult(sourceRead);

    const photonstack::ComaReducer reducer;
    const auto reductionResult = reducer.reduceUsingDetectionImage(sourceRead.image, detectionRead.image, options);
    checkResult(reductionResult);

    const auto writeResult = codec.write(reductionResult.image, *outputPath);
    checkResult(writeResult);

    std::cout << "{\n"
              << "  \"type\": \"complete\",\n"
              << "  \"command\": \"stars coma\",\n"
              << "  \"stars\": " << reductionResult.stars << ",\n"
              << "  \"correctedStars\": " << reductionResult.correctedStars << ",\n"
              << "  \"averageEccentricity\": " << reductionResult.averageEccentricity << ",\n"
              << "  \"fitsValues\": \"scientific\",\n"
              << "  \"detectionDomain\": \"display\",\n"
              << "  \"output\": \"" << jsonEscape(outputPath->string()) << "\"\n"
              << "}\n";
    return 0;
}

} // namespace photonstack::cli
