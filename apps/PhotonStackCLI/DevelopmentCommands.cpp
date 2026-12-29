#include "ImageCommands.hpp"
#include "CommandOutput.hpp"
#include "ImageCommandSupport.hpp"
#include "photonstack/AstroDevelop.hpp"
#include "photonstack/ColorAdjuster.hpp"
#include "photonstack/Deconvolution.hpp"
#include "photonstack/DisplayGridReducer.hpp"
#include "photonstack/FitsCodec.hpp"
#include "photonstack/LocalContrast.hpp"
#include "photonstack/NoiseReducer.hpp"
#include "photonstack/NonlocalDenoiser.hpp"
#include "photonstack/PsfHomogenizer.hpp"
#include "photonstack/ReconstructionProtection.hpp"
#include "photonstack/ScientificDisplayBridge.hpp"
#include "photonstack/Sharpen.hpp"
#include "photonstack/Stretch.hpp"
#include <iostream>
#include <algorithm>
#include <cctype>
#include <cmath>
#include <iomanip>
#include <utility>

namespace photonstack::cli {

// FITS-to-FITS corrections retain the original scientific sample range.
// Pass the display result by reference to avoid copying a full RGBA plane.
static bool writeDisplayAdjustment(const ImageCodec& codec, const std::filesystem::path& input,
                                   const std::filesystem::path& output, const ImageBuffer& original,
                                   const ImageBuffer& adjusted) {
    if (!isFitsPath(input) || !isFitsPath(output)) {
        checkResult(codec.write(adjusted, output));
        return false;
    }
    const auto scientific = codec.read(input, scientificFitsReadOptions());
    checkResult(scientific);
    const auto bridged = ScientificDisplayBridge().applyCorrections(scientific.image, original, adjusted);
    checkResult(bridged);
    checkResult(codec.write(bridged.image, output));
    return true;
}

int developImage(const Arguments& args) {
    if (args.size() == 1 && (args[0] == "--help" || args[0] == "-h" || args[0] == "help")) {
        std::cout << R"(PhotonStack develop: render a linear RGB image with statistical stellar balance.

Usage:
  photonstack develop --input <linear-image> --output <image> [options]

Options (defaults in parentheses):
  --stellar-balance on|off       Statistical stellar white balance (on).
  --tone-curve rational|asinh    Tone mapping curve (rational).
  --color-transfer linear-light|legacy-code
                               Color mixing space (linear-light). Use legacy-code to replay earlier renders.
  --brightness <number>         Brightness multiplier (1).
  --tone-scale <number>         Linear tone scale; 0 estimates it automatically (0).
  --white-point <number>        Asinh highlight reference; 0 is automatic (0).
  --background <number>         Display background level (0.025).
  --sky-percentile <number>     Sky reference quantile, 0.05 to 0.5 (0.5).
  --saturation <number>         Color saturation (1).
  --shadow-neutralization <n>   Low-signal color neutralization (0).
  --star-exposure <number>      Stellar flux multiplier (1).
  --star-peak-threshold <n>     Bright-star attenuation threshold (0).
  --star-color-cleanup <n>      Stellar color-fringe cleanup (0).
  --red-gain <number>           Additional red multiplier (1).
  --green-gain <number>         Additional green multiplier (1).
  --blue-gain <number>          Additional blue multiplier (1).
  --statistics-reference <file> Use a matching linear image for tone statistics;
                               output must be a new file.
  --help, -h, help              Show this help without processing images.

Correct background gradients before development. Statistical stellar balance
is not catalog-based photometric calibration. A statistics reference must match
the input's geometry, linear units and calibration; it supplies tone statistics,
not output pixels. Inspect the result at native scale before accepting it.
)";
        return 0;
    }
    std::optional<std::filesystem::path> inputPath, outputPath, statisticsPath;
    photonstack::AstroDevelopOptions options;
    for (std::size_t i = 0; i < args.size(); ++i) {
        const auto& arg = args[i];
        const Option option(args, i);
        if (arg == "--stellar-balance") {
            options.stellarBalance = option.onOff();
            continue;
        }
        const auto value = option.value();
        if (arg == "--input")
            inputPath = value;
        else if (arg == "--output")
            outputPath = value;
        else if (arg == "--statistics-reference")
            statisticsPath = value;
        else if (arg == "--tone-curve") {
            if (value != "rational" && value != "asinh") {
                printError("ArgumentInvalid", "--tone-curve requires rational or asinh");
                return 1;
            }
            options.toneCurve = value == "asinh" ? photonstack::AstroToneCurve::Asinh : photonstack::AstroToneCurve::Rational;
        } else if (arg == "--color-transfer") {
            if (value != "linear-light" && value != "legacy-code") {
                printError("ArgumentInvalid", "--color-transfer requires linear-light or legacy-code");
                return 1;
            }
            options.linearDisplayColor = value == "linear-light";
        } else {
            float* target = nullptr;
            if (arg == "--background")
                target = &options.background;
            else if (arg == "--sky-percentile")
                target = &options.skyPercentile;
            else if (arg == "--brightness")
                target = &options.brightness;
            else if (arg == "--tone-scale")
                target = &options.toneScale;
            else if (arg == "--white-point")
                target = &options.whitePoint;
            else if (arg == "--star-exposure")
                target = &options.starExposure;
            else if (arg == "--star-peak-threshold")
                target = &options.starPeakThreshold;
            else if (arg == "--star-color-cleanup")
                target = &options.starColorCleanup;
            else if (arg == "--shadow-neutralization")
                target = &options.shadowNeutralization;
            else if (arg == "--saturation")
                target = &options.saturation;
            else if (arg == "--red-gain")
                target = &options.gains[0];
            else if (arg == "--green-gain")
                target = &options.gains[1];
            else if (arg == "--blue-gain")
                target = &options.gains[2];
            else {
                printError("ArgumentInvalid", "Unknown develop argument: " + arg);
                return 1;
            }
            try {
                *target = parseFiniteFloat(value);
            } catch (const std::exception&) {
                printError("ArgumentInvalid", arg + " requires a finite number");
                return 1;
            }
        }
    }
    if (!inputPath || !outputPath) {
        printError("ArgumentMissing", "develop requires --input <linear image> --output <image>");
        return 1;
    }
    if (statisticsPath && std::filesystem::exists(std::filesystem::symlink_status(*outputPath))) {
        printError("ArgumentInvalid", "Shared-reference development requires a new output path");
        return 1;
    }
    requireDistinctOutput(*outputPath, {inputPath, statisticsPath});
    const photonstack::ImageCodec codec;
    auto readOptions = scientificFitsReadOptions();
    readOptions.fits.debayer = true;
    const auto input = codec.read(*inputPath, readOptions);
    checkResult(input);
    photonstack::ImageBuffer statistics;
    if (statisticsPath) {
        auto reference = codec.read(*statisticsPath, readOptions);
        checkResult(reference);
        statistics = std::move(reference.image);
    }
    const auto result = photonstack::AstroDevelop().apply(input.image, options, statisticsPath ? &statistics : nullptr);
    checkResult(result);
    const auto written = codec.write(result.image, *outputPath);
    checkResult(written);
    std::cout << "{\n  \"type\": \"complete\",\n  \"command\": \"develop\",\n"
              << "  \"balanceMethod\": \"" << (options.stellarBalance ? "statistical-stars" : "manual") << "\",\n"
              << "  \"colorTransfer\": \"" << (options.linearDisplayColor ? "linear-light" : "legacy-code") << "\",\n"
              << "  \"calibrationStars\": " << result.calibrationStars << ",\n"
              << "  \"adjustedStars\": " << result.adjustedStars << ",\n"
              << "  \"colorCleanedStars\": " << result.colorCleanedStars << ",\n"
              << "  \"statisticsReference\": \"" << jsonEscape(statisticsPath ? statisticsPath->string() : "") << "\",\n"
              << "  \"gains\": [" << result.gains[0] << ", " << result.gains[1] << ", " << result.gains[2] << "],\n"
              << "  \"sky\": [" << result.sky[0] << ", " << result.sky[1] << ", " << result.sky[2] << "],\n"
              << "  \"skyPercentile\": " << options.skyPercentile << ",\n"
              << "  \"toneScale\": " << result.toneScale << ",\n"
              << "  \"shadowNoise\": " << result.shadowNoise << ",\n"
              << "  \"whitePoint\": " << result.whitePoint << ",\n"
              << "  \"toneCurve\": \"" << (options.toneCurve == photonstack::AstroToneCurve::Asinh ? "asinh" : "rational") << "\",\n"
              << "  \"output\": \"" << jsonEscape(outputPath->string()) << "\"\n}\n";
    return 0;
}

int stretchImage(const Arguments& args) {
    std::optional<std::filesystem::path> inputPath;
    std::optional<std::filesystem::path> outputPath;
    photonstack::StretchOptions options;
    photonstack::AutoStretchOptions autoOptions;
    bool useAuto = false;

    for (std::size_t i = 0; i < args.size(); ++i) {
        const auto& arg = args[i];
        const Option option(args, i);
        if (arg == "--input") {
            inputPath = option.image();
        } else if (arg == "--output") {
            outputPath = option.image();
        } else if (arg == "--auto") {
            useAuto = true;
        } else if (arg == "--black") {
            options.blackPoint = option.number();
        } else if (arg == "--mid") {
            options.midPoint = option.number();
        } else if (arg == "--white") {
            options.whitePoint = option.number();
        } else if (arg == "--arcsinh") {
            options.arcsinhStrength = option.number();
            autoOptions.arcsinhStrength = options.arcsinhStrength;
        } else if (arg == "--target-background") {
            autoOptions.targetBackground = option.number();
        } else if (arg == "--shadows-sigma") {
            autoOptions.shadowsSigma = option.number();
        } else {
            printError("ArgumentInvalid", "Unknown stretch argument: " + arg);
            return 1;
        }
    }

    if (!inputPath.has_value()) {
        printError("ArgumentMissing", "stretch requires --input <image>");
        return 1;
    }
    if (!outputPath.has_value()) {
        printError("ArgumentMissing", "stretch requires --output <image>");
        return 1;
    }

    requireDistinctOutput(*outputPath, {inputPath});
    const photonstack::ImageCodec codec;
    const auto readResult = codec.read(*inputPath, scientificFitsReadOptions());
    checkResult(readResult);

    const photonstack::Stretch stretch;
    const auto result =
        useAuto ? stretch.applyAuto(readResult.image, autoOptions) : stretch.apply(readResult.image, options);
    checkResult(result);

    const auto writeResult = codec.write(result.image, *outputPath);
    checkResult(writeResult);

    std::cout << "{\n"
              << "  \"type\": \"complete\",\n"
              << "  \"command\": \"stretch\",\n"
              << "  \"auto\": " << (useAuto ? "true" : "false") << ",\n"
              << "  \"inputValueDomain\": \"scientific\",\n"
              << "  \"outputValueDomain\": \"display-stretch\",\n"
              << "  \"output\": \"" << jsonEscape(outputPath->string()) << "\"\n"
              << "}\n";
    return 0;
}

int applyCurves(const Arguments& args) {
    std::optional<std::filesystem::path> inputPath;
    std::optional<std::filesystem::path> outputPath;
    photonstack::CurvesOptions options;
    photonstack::ImageReadOptions displayReadOptions;
    displayReadOptions.raw.linearOutput = false;

    for (std::size_t i = 0; i < args.size(); ++i) {
        const auto& arg = args[i];
        const Option option(args, i);
        if (arg == "--input") {
            inputPath = option.image();
        } else if (arg == "--output") {
            outputPath = option.image();
        } else if (arg == "--points") {
            if (i + 1 >= args.size()) {
                printError("ArgumentMissing", "--points requires input:output pairs");
                return 1;
            }
            const auto parsed = parseCurvePoints(args[++i]);
            if (!parsed.has_value()) {
                printError("ArgumentInvalid", "--points must look like 0:0,0.5:0.6,1:1");
                return 1;
            }
            options.points = parsed->points;
        } else if (arg == "--channel") {
            if (i + 1 >= args.size()) {
                printError("ArgumentMissing", "--channel requires rgb, red, green, blue, or luminance");
                return 1;
            }
            const auto parsed = parseCurveChannel(args[++i]);
            if (!parsed.has_value()) {
                printError("ArgumentInvalid", "--channel must be rgb, red, green, blue, or luminance");
                return 1;
            }
            options.channel = *parsed;
        } else if (arg == "--preserve-gamut") {
            const auto value = option.value("on or off");
            if (value != "on" && value != "off") {
                printError("ArgumentInvalid", "--preserve-gamut requires on or off");
                return 1;
            }
            options.preserveLuminanceGamut = value == "on";
        } else if (arg.starts_with("--raw-")) {
            parseRawDecodeArgument(args, i, displayReadOptions.raw);
        } else {
            printError("ArgumentInvalid", "Unknown curves argument: " + arg);
            return 1;
        }
    }

    if (!inputPath.has_value() || !outputPath.has_value()) {
        printError("ArgumentMissing", "curves requires --input <image> and --output <image>");
        return 1;
    }

    displayReadOptions.fits.maskNonFinitePixels = true;
    requireDistinctOutput(*outputPath, {inputPath});
    const photonstack::ImageCodec codec;
    const auto displayRead = codec.read(*inputPath, displayReadOptions);
    checkResult(displayRead);
    const photonstack::Curves curves;
    const auto result = curves.apply(displayRead.image, options);
    checkResult(result);

    const bool scientificBridge = writeDisplayAdjustment(codec, *inputPath, *outputPath, displayRead.image, result.image);
    std::cout << "{\n"
              << "  \"type\": \"complete\",\n"
              << "  \"command\": \"curves\",\n"
              << "  \"channel\": \"" << curveChannelName(options.channel) << "\",\n"
              << "  \"valueDomain\": \"" << (scientificBridge ? "scientific-display-bridge" : "display")
              << "\",\n"
              << "  \"output\": \"" << jsonEscape(outputPath->string()) << "\"\n"
              << "}\n";
    return 0;
}

int protectReconstruction(const Arguments& args) {
    std::optional<std::filesystem::path> input, reference, mask, output;
    photonstack::ReconstructionProtectionOptions options;
    for (std::size_t i = 0; i < args.size(); ++i) {
        const auto& arg = args[i];
        const Option option(args, i);
        if (arg == "--input" || arg == "--reference" || arg == "--mask" || arg == "--output") {
            const std::filesystem::path path = option.value("a FITS path");
            if (arg == "--input") input = path;
            else if (arg == "--reference") reference = path;
            else if (arg == "--mask") mask = path;
            else output = path;
        } else if (arg == "--background-sigma" || arg == "--amount") {
            if (i + 1 == args.size()) { printError("ArgumentMissing", arg + " requires a finite number"); return 1; }
            try {
                const double value = parseFiniteFloat(args[++i]);
                if (arg == "--amount") options.amount = value;
                else options.backgroundSigma = value;
            } catch (const std::exception&) { printError("ArgumentInvalid", arg + " requires a finite number"); return 1; }
        } else { printError("ArgumentInvalid", "Unknown protect-reconstruction argument: " + arg); return 1; }
    }
    if (options.amount < 0 || options.amount > 1 || options.backgroundSigma < .25 || options.backgroundSigma > 64) {
        printError("ArgumentInvalid", "Protection amount must be in [0,1] and background sigma in [0.25,64]"); return 1;
    }
    if (!input || !reference || !mask || !output || !photonstack::isFitsPath(*input) ||
        !photonstack::isFitsPath(*reference) || !photonstack::isFitsPath(*mask) || !photonstack::isFitsPath(*output)) {
        printError("ArgumentMissing", "protect-reconstruction requires FITS --input, --reference, --mask and --output"); return 1;
    }
    for (const auto& source : {*input, *reference, *mask}) {
        std::error_code ec;
        const bool sameFile = std::filesystem::equivalent(source, *output, ec);
        ec.clear();
        const auto sourcePath = std::filesystem::weakly_canonical(source, ec);
        if (ec) { printError("PathInvalid", ec.message()); return 1; }
        const auto outputPath = std::filesystem::weakly_canonical(*output, ec);
        if (ec) { printError("PathInvalid", ec.message()); return 1; }
        if (sameFile || sourcePath == outputPath) {
            printError("OutputConflictsWithInput", "Protection output must not overwrite any input"); return 1;
        }
    }
    const photonstack::ImageCodec codec;
    const auto readOptions = scientificFitsReadOptions();
    const auto image = codec.read(*input, readOptions);
    checkResult(image);
    const auto direct = codec.read(*reference, readOptions);
    checkResult(direct);
    const auto weights = codec.read(*mask, readOptions);
    checkResult(weights);
    const auto result = photonstack::ReconstructionProtection{}.apply(image.image, direct.image, weights.image, options);
    checkResult(result);
    const auto written = codec.write(result.image, *output);
    checkResult(written);
    std::cout << "{\n  \"type\": \"complete\",\n  \"command\": \"protect-reconstruction\",\n"
              << "  \"fitsValues\": \"scientific\",\n  \"clampOutput\": false,\n"
              << "  \"backgroundSigma\": " << options.backgroundSigma << ",\n"
              << "  \"amount\": " << options.amount << ",\n"
              << "  \"protectedPixels\": " << result.protectedPixels << ",\n"
              << "  \"output\": \"" << jsonEscape(output->string()) << "\"\n}\n";
    return 0;
}

int applyLocalContrast(const Arguments& args) {
    std::optional<std::filesystem::path> inputPath;
    std::optional<std::filesystem::path> outputPath;
    photonstack::LocalContrastOptions options;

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
        } else if (arg == "--protect-structure") {
            const auto value = option.value("on or off");
            if (value != "on" && value != "off") { printError("ArgumentInvalid", "--protect-structure requires on or off"); return 1; }
            options.protectStructure = value == "on";
        } else if (arg == "--continuum-curve") {
            if (i + 1 >= args.size()) { printError("ArgumentMissing", "--continuum-curve requires input:output pairs"); return 1; }
            const auto parsed = parseCurvePoints(args[++i]);
            if (!parsed.has_value()) { printError("ArgumentInvalid", "--continuum-curve requires input:output pairs"); return 1; }
            options.continuumCurvePoints = parsed->points;
        } else if (arg == "--star-chroma") {
            if (i + 1 >= args.size()) { printError("ArgumentMissing", "--star-chroma requires a number in [0,1]"); return 1; }
            try { options.starChroma = parseFiniteFloat(args[++i]); }
            catch (const std::exception&) { printError("ArgumentInvalid", "--star-chroma requires a number in [0,1]"); return 1; }
        } else if (arg == "--fine-radius") {
            if (i + 1 >= args.size()) { printError("ArgumentMissing", "--fine-radius requires a positive integer"); return 1; }
            try { options.fineRadius = parseUnsignedInteger<std::uint32_t>(args[++i]); }
            catch (const std::exception&) { printError("ArgumentInvalid", "--fine-radius requires a positive integer"); return 1; }
        } else {
            printError("ArgumentInvalid", "Unknown local-contrast argument: " + arg);
            return 1;
        }
    }

    if (!inputPath.has_value() || !outputPath.has_value()) {
        printError("ArgumentMissing", "local-contrast requires --input <image> and --output <image>");
        return 1;
    }

    if (!options.continuumCurvePoints.empty() &&
        (photonstack::isFitsPath(*inputPath) || photonstack::isFitsPath(*outputPath))) {
        printError("ArgumentInvalid", "--continuum-curve requires display image input and output, not FITS");
        return 1;
    }

    const bool scientificOutput = photonstack::isFitsPath(*outputPath);
    options.clampOutput = !scientificOutput;
    requireDistinctOutput(*outputPath, {inputPath});
    const photonstack::ImageCodec codec;
    const auto readResult = codec.read(*inputPath, scientificFitsReadOptions());
    checkResult(readResult);
    const photonstack::LocalContrast localContrast;
    const auto result = localContrast.apply(readResult.image, options);
    checkResult(result);
    const auto writeResult = codec.write(result.image, *outputPath);
    checkResult(writeResult);
    std::cout << "{\n"
              << "  \"type\": \"complete\",\n"
              << "  \"command\": \"local-contrast\",\n"
              << "  \"fitsValues\": \"scientific\",\n"
              << "  \"clampOutput\": " << (options.clampOutput ? "true" : "false") << ",\n"
              << "  \"output\": \"" << jsonEscape(outputPath->string()) << "\"\n"
              << "}\n";
    return 0;
}

int suppressDisplayGrid(const Arguments& args) {
    std::optional<std::filesystem::path> input, output;
    photonstack::DisplayGridReductionOptions options;
    for (std::size_t i = 0; i < args.size(); ++i) {
        const auto& arg = args[i];
        const Option option(args, i);
        if (arg != "--input" && arg != "--output" && arg != "--amount") {
            printError("ArgumentInvalid", "Unknown suppress-grid argument: " + arg); return 1;
        }
        const auto& value = option.value();
        if (arg == "--input") input = value;
        else if (arg == "--output") output = value;
        else {
            try {
                std::size_t used = 0;
                options.amount = std::stod(value, &used);
                if (used != value.size() || !std::isfinite(options.amount) || options.amount < 0 || options.amount > 1)
                    throw std::invalid_argument("range");
            } catch (const std::exception&) {
                printError("ArgumentInvalid", "--amount must be finite and in [0,1]"); return 1;
            }
        }
    }
    if (!input || !output || input->empty() || output->empty()) {
        printError("ArgumentMissing", "suppress-grid requires --input and --output"); return 1;
    }
    const auto displayPath = [](const std::filesystem::path& path) {
        auto suffix = path.extension().string();
        std::transform(suffix.begin(), suffix.end(), suffix.begin(), [](unsigned char c) { return std::tolower(c); });
        return suffix == ".tiff" || suffix == ".tif" || suffix == ".png";
    };
    if (!displayPath(*input) || !displayPath(*output)) {
        printError("ArgumentInvalid", "suppress-grid requires TIFF or PNG display input and output"); return 1;
    }
    std::error_code ec;
    const auto status = std::filesystem::symlink_status(*output, ec);
    if (ec && ec != std::errc::no_such_file_or_directory) { printError("PathInvalid", ec.message()); return 1; }
    if (status.type() != std::filesystem::file_type::not_found && status.type() != std::filesystem::file_type::none) {
        printError("OutputExists", "Grid reduction requires a new output path"); return 1;
    }
    const photonstack::ImageCodec codec;
    const auto read = codec.read(*input);
    checkResult(read);
    const auto result = photonstack::DisplayGridReducer{}.apply(read.image, options);
    checkResult(result);
    photonstack::ImageWriteOptions writeOptions;
    writeOptions.bitDepth = photonstack::ImageWriteBitDepth::Sixteen;
    const auto written = codec.write(result.image, *output, writeOptions);
    checkResult(written);
    std::cout << "{\"type\":\"complete\",\"command\":\"suppress-grid\",\"valueDomain\":\"display-srgb\","
                 "\"bitDepth\":16,\"filterOrder\":128,\"amount\":" << std::setprecision(17) << options.amount
              << ",\"output\":\"" << jsonEscape(output->string()) << "\"}\n";
    return 0;
}

int denoiseNonlocal(const Arguments& args) {
    std::optional<std::filesystem::path> input, blend, output;
    photonstack::NonlocalDenoiseOptions options;
    bool specifiedH = false;
    for (std::size_t i = 0; i < args.size(); ++i) {
        const auto& arg = args[i];
        const Option option(args, i);
        if (arg == "--input" || arg == "--blend-map" || arg == "--output") {
            const std::filesystem::path path = option.value("a FITS path");
            if (arg == "--input") input = path;
            else if (arg == "--blend-map") blend = path;
            else output = path;
        } else if (arg == "--mode") {
            const auto& mode = option.value("luminance or conservative-rgb");
            if (mode == "luminance") options.mode = photonstack::NonlocalDenoiseMode::Luminance;
            else if (mode == "conservative-rgb") options.mode = photonstack::NonlocalDenoiseMode::ConservativeRGB;
            else { printError("ArgumentInvalid", "--mode requires luminance or conservative-rgb"); return 1; }
        } else if (arg == "--h" || arg == "--red-weight" || arg == "--green-weight" || arg == "--blue-weight") {
            if (i + 1 == args.size()) { printError("ArgumentMissing", arg + " requires a finite nonnegative number"); return 1; }
            double value;
            try {
                const auto& text = args[++i];
                std::size_t used = 0;
                value = std::stod(text, &used);
                if (used != text.size() || !std::isfinite(value) || value < 0 || (arg != "--h" && value > 1024))
                    throw std::invalid_argument("range");
            } catch (const std::exception&) { printError("ArgumentInvalid", arg + " has an invalid numeric value"); return 1; }
            if (arg == "--h") { options.h = value; specifiedH = true; }
            else options.luminanceWeights[arg == "--red-weight" ? 0 : arg == "--green-weight" ? 1 : 2] = value;
        } else { printError("ArgumentInvalid", "Unknown denoise-nonlocal argument: " + arg); return 1; }
    }
    if (options.luminanceWeights[0] + options.luminanceWeights[1] + options.luminanceWeights[2] == 0) {
        printError("ArgumentInvalid", "At least one luminance weight must be positive"); return 1;
    }
    if (!input || !blend || !output || !specifiedH || !photonstack::isFitsPath(*input) ||
        !photonstack::isFitsPath(*blend) || !photonstack::isFitsPath(*output)) {
        printError("ArgumentMissing", "denoise-nonlocal requires FITS --input, --blend-map, --output and explicit --h"); return 1;
    }
    std::error_code ec;
    const auto status = std::filesystem::symlink_status(*output, ec);
    if (ec && ec != std::errc::no_such_file_or_directory) { printError("PathInvalid", ec.message()); return 1; }
    if (status.type() != std::filesystem::file_type::not_found && status.type() != std::filesystem::file_type::none) {
        printError("OutputExists", "Nonlocal denoising requires a new output path"); return 1;
    }
    const auto info = photonstack::FitsCodec{}.inspect(*input);
    checkResult(info);
    if (info.metadata.channels < 3) { printError("ImageBufferInvalid", "Nonlocal denoising requires RGB, not CFA or grayscale"); return 1; }
    const photonstack::ImageCodec codec;
    const auto image = codec.read(*input, scientificFitsReadOptions());
    checkResult(image);
    const auto mask = codec.read(*blend, scientificFitsReadOptions());
    checkResult(mask);
    const auto result = photonstack::NonlocalDenoiser{}.apply(image.image, mask.image, options);
    checkResult(result);
    const auto written = codec.write(result.image, *output);
    checkResult(written);
    std::cout << "{\n  \"type\": \"complete\",\n  \"command\": \"denoise-nonlocal\",\n"
              << "  \"fitsValues\": \"scientific\",\n  \"clampOutput\": false,\n"
              << "  \"mode\": \"" << (options.mode == photonstack::NonlocalDenoiseMode::ConservativeRGB ? "conservative-rgb" : "luminance") << "\",\n"
              << "  \"patchWidth\": 7,\n  \"searchWidth\": 11,\n"
              << "  \"h\": " << std::setprecision(17) << options.h << ",\n"
              << "  \"luminanceWeights\": [" << options.luminanceWeights[0] << ", "
              << options.luminanceWeights[1] << ", " << options.luminanceWeights[2] << "],\n"
              << "  \"output\": \"" << jsonEscape(output->string()) << "\"\n}\n";
    return 0;
}

int denoiseImage(const Arguments& args) {
    std::optional<std::filesystem::path> inputPath;
    std::optional<std::filesystem::path> outputPath;
    photonstack::NoiseReductionOptions options;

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
        } else if (arg == "--chroma-amount") {
            options.chromaAmount = option.number("a number between 0 and 1");
        } else {
            printError("ArgumentInvalid", "Unknown denoise argument: " + arg);
            return 1;
        }
    }

    if (!inputPath.has_value() || !outputPath.has_value()) {
        printError("ArgumentMissing", "denoise requires --input <image> and --output <image>");
        return 1;
    }

    const bool scientificOutput = photonstack::isFitsPath(*outputPath);
    options.clampOutput = !scientificOutput;
    requireDistinctOutput(*outputPath, {inputPath});
    const photonstack::ImageCodec codec;
    const auto readResult = codec.read(*inputPath, scientificFitsReadOptions());
    checkResult(readResult);
    const photonstack::NoiseReducer reducer;
    const auto result = reducer.reduce(readResult.image, options);
    checkResult(result);
    const auto writeResult = codec.write(result.image, *outputPath);
    checkResult(writeResult);
    std::cout << "{\n"
              << "  \"type\": \"complete\",\n"
              << "  \"command\": \"denoise\",\n"
              << "  \"fitsValues\": \"scientific\",\n"
              << "  \"clampOutput\": " << (options.clampOutput ? "true" : "false") << ",\n"
              << "  \"output\": \"" << jsonEscape(outputPath->string()) << "\"\n"
              << "}\n";
    return 0;
}

int psfMatchImage(const Arguments& args) {
    std::optional<std::filesystem::path> inputPath, outputPath;
    photonstack::PsfHomogenizeOptions options;
    bool hasXX = false, hasYY = false, hasXY = false;
    for (std::size_t i = 0; i < args.size(); ++i) {
        const auto& arg = args[i];
        const Option option(args, i);
        const auto& value = option.value();
        if (arg == "--input")
            inputPath = value;
        else if (arg == "--output")
            outputPath = value;
        else {
            try {
                const auto number = parseFiniteFloat(value);
                if (arg == "--cov-xx") {
                    options.covarianceXX = number;
                    hasXX = true;
                } else if (arg == "--cov-yy") {
                    options.covarianceYY = number;
                    hasYY = true;
                } else if (arg == "--cov-xy") {
                    options.covarianceXY = number;
                    hasXY = true;
                } else if (arg == "--strength")
                    options.strength = number;
                else {
                    printError("ArgumentInvalid", "Unknown psf-match argument: " + arg);
                    return 1;
                }
            } catch (const std::exception&) {
                printError("ArgumentInvalid", arg + " requires a finite number");
                return 1;
            }
        }
    }
    if (!inputPath || !outputPath || !hasXX || !hasYY || !hasXY) {
        printError("ArgumentMissing", "psf-match requires input, output and all three covariance components");
        return 1;
    }
    if (!photonstack::isFitsPath(*inputPath) || !photonstack::isFitsPath(*outputPath)) {
        printError("ArgumentInvalid",
                   "psf-match requires linear FITS input and FITS output to preserve signed samples");
        return 1;
    }
    requireDistinctOutput(*outputPath, {inputPath});
    const photonstack::ImageCodec codec;
    const auto read = codec.read(*inputPath, scientificFitsReadOptions());
    checkResult(read);
    const auto result = photonstack::PsfHomogenizer{}.apply(read.image, options);
    checkResult(result);
    const auto written = codec.write(result.image, *outputPath);
    checkResult(written);
    std::cout << "{\"type\":\"complete\",\"command\":\"psf-match\",\"whiteNoiseGain\":" << result.whiteNoiseGain
              << ",\"kernel\":[";
    for (std::size_t i = 0; i < result.kernel.size(); ++i) {
        if (i)
            std::cout << ',';
        std::cout << result.kernel[i];
    }
    std::cout << "],\"output\":\"" << jsonEscape(outputPath->string()) << "\"}\n";
    return 0;
}

int sharpenImage(const Arguments& args) {
    std::optional<std::filesystem::path> inputPath;
    std::optional<std::filesystem::path> outputPath;
    photonstack::SharpenOptions options;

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
        } else {
            printError("ArgumentInvalid", "Unknown sharpen argument: " + arg);
            return 1;
        }
    }

    if (!inputPath.has_value() || !outputPath.has_value()) {
        printError("ArgumentMissing", "sharpen requires --input <image> and --output <image>");
        return 1;
    }

    const bool scientificOutput = photonstack::isFitsPath(*outputPath);
    options.clampOutput = !scientificOutput;
    requireDistinctOutput(*outputPath, {inputPath});
    const photonstack::ImageCodec codec;
    const auto readResult = codec.read(*inputPath, scientificFitsReadOptions());
    checkResult(readResult);
    const photonstack::Sharpen sharpen;
    const auto result = sharpen.unsharpMask(readResult.image, options);
    checkResult(result);
    const auto writeResult = codec.write(result.image, *outputPath);
    checkResult(writeResult);
    std::cout << "{\n"
              << "  \"type\": \"complete\",\n"
              << "  \"command\": \"sharpen\",\n"
              << "  \"fitsValues\": \"scientific\",\n"
              << "  \"clampOutput\": " << (options.clampOutput ? "true" : "false") << ",\n"
              << "  \"output\": \"" << jsonEscape(outputPath->string()) << "\"\n"
              << "}\n";
    return 0;
}

int deconvolveImage(const Arguments& args) {
    std::optional<std::filesystem::path> inputPath;
    std::optional<std::filesystem::path> outputPath;
    photonstack::DeconvolutionOptions options;

    for (std::size_t i = 0; i < args.size(); ++i) {
        const auto& arg = args[i];
        const Option option(args, i);
        if (arg == "--input") {
            inputPath = option.image();
        } else if (arg == "--output") {
            outputPath = option.image();
        } else if (arg == "--iterations") {
            options.iterations = option.integer();
        } else if (arg == "--radius") {
            options.radius = option.integer();
        } else if (arg == "--sigma") {
            options.sigma = option.number("a positive number");
        } else {
            printError("ArgumentInvalid", "Unknown deconvolve argument: " + arg);
            return 1;
        }
    }

    if (!inputPath.has_value() || !outputPath.has_value()) {
        printError("ArgumentMissing", "deconvolve requires --input <image> and --output <image>");
        return 1;
    }

    const bool scientificOutput = photonstack::isFitsPath(*outputPath);
    options.clampOutput = !scientificOutput;
    requireDistinctOutput(*outputPath, {inputPath});
    const photonstack::ImageCodec codec;
    const auto readResult = codec.read(*inputPath, scientificFitsReadOptions());
    checkResult(readResult);

    const photonstack::Deconvolution deconvolution;
    const auto result = deconvolution.richardsonLucy(readResult.image, options);
    checkResult(result);

    const auto writeResult = codec.write(result.image, *outputPath);
    checkResult(writeResult);
    std::cout << "{\n"
              << "  \"type\": \"complete\",\n"
              << "  \"command\": \"deconvolve\",\n"
              << "  \"fitsValues\": \"scientific\",\n"
              << "  \"clampOutput\": " << (options.clampOutput ? "true" : "false") << ",\n"
              << "  \"output\": \"" << jsonEscape(outputPath->string()) << "\"\n"
              << "}\n";
    return 0;
}

int coolContinuum(const Arguments& args) {
    std::optional<std::filesystem::path> input, output;
    photonstack::ContinuumCoolingOptions options;
    for (std::size_t i = 0; i < args.size(); ++i) {
        const auto& arg = args[i];
        const Option option(args, i);
        if (arg != "--input" && arg != "--output" && arg != "--amount" && arg != "--radius" && arg != "--estimator") {
            printError("ArgumentInvalid", "Unknown cool-continuum argument: " + arg); return 1;
        }
        const auto& value = option.value();
        try {
            if (arg == "--input") input = value;
            else if (arg == "--output") output = value;
            else if (arg == "--estimator") {
                if (value == "source-excluded") options.estimator = photonstack::CoolingContinuumEstimator::SourceExcluded;
                else if (value == "opening") options.estimator = photonstack::CoolingContinuumEstimator::Opening;
                else throw std::invalid_argument("estimator must be source-excluded or opening");
            }
            else if (arg == "--radius") options.radius = parseUnsignedInteger<std::uint32_t>(value);
            else {
                std::size_t consumed = 0;
                options.amount = std::stod(value, &consumed);
                if (consumed != value.size() || !std::isfinite(options.amount))
                    throw std::invalid_argument("finite number required");
            }
        } catch (const std::exception&) {
            printError("ArgumentInvalid", "Invalid value for " + arg); return 1;
        }
    }
    if (!input || !output || input->empty() || output->empty() || options.amount < 0 || options.amount > .12 ||
        options.radius < 4 || options.radius > 64) {
        printError("ArgumentInvalid", "Input/output required; amount in [0,0.12], radius in [4,64]"); return 1;
    }
    if (photonstack::isFitsPath(*input) || photonstack::isFitsPath(*output)) {
        printError("ArgumentInvalid", "Continuum cooling requires non-FITS display input and output"); return 1;
    }
    std::error_code ec;
    const bool equivalent = std::filesystem::equivalent(*input, *output, ec);
    const auto source = std::filesystem::weakly_canonical(*input, ec);
    if (ec) { printError("ArgumentInvalid", ec.message()); return 1; }
    const auto destination = std::filesystem::weakly_canonical(*output, ec);
    if (ec) { printError("ArgumentInvalid", ec.message()); return 1; }
    if (equivalent || source == destination) {
        printError("OutputConflictsWithInput", "Continuum cooling output must not overwrite its input"); return 1;
    }
    const photonstack::ImageCodec codec;
    photonstack::ImageReadOptions readOptions;
    readOptions.raw.linearOutput = false;
    const auto read = codec.read(*input, readOptions);
    checkResult(read);
    const auto result = photonstack::LocalContrast{}.coolContinuum(read.image, options);
    checkResult(result);
    const auto write = codec.write(result.image, *output);
    checkResult(write);
    std::cout << "{\"type\":\"complete\",\"command\":\"color cool-continuum\","
                 "\"valueDomain\":\"display\",\"output\":\"" << jsonEscape(output->string()) << "\"}\n";
    return 0;
}

int adjustColor(const std::string& mode, const Arguments& args) {
    std::optional<std::filesystem::path> inputPath;
    std::optional<std::filesystem::path> outputPath;
    photonstack::BackgroundNeutralizationOptions neutralizeOptions;
    photonstack::SaturationOptions saturationOptions;
    photonstack::GreenCastSuppressionOptions greenOptions;

    for (std::size_t i = 0; i < args.size(); ++i) {
        const auto& arg = args[i];
        const Option option(args, i);
        if (arg == "--input") {
            inputPath = option.image();
        } else if (arg == "--output") {
            outputPath = option.image();
        } else if (arg == "--strength" && mode == "neutralize") {
            neutralizeOptions.strength = option.number("a number between 0 and 1");
        } else if (arg == "--amount" && mode == "saturate") {
            saturationOptions.amount = option.number();
        } else if (arg == "--amount" && mode == "remove-green") {
            greenOptions.amount = option.number();
        } else if (arg == "--background-limit" && mode == "remove-green") {
            greenOptions.backgroundLimit = option.number();
        } else if (arg == "--green-threshold" && mode == "remove-green") {
            greenOptions.greenExcessThreshold = option.number();
        } else if (arg == "--green-method" && mode == "remove-green") {
            const auto value = option.value("background or average-neutral");
            if (value != "background" && value != "average-neutral") { printError("ArgumentInvalid", "--green-method requires background or average-neutral"); return 1; }
            greenOptions.averageNeutral = value == "average-neutral";
        } else if (arg == "--preserve-lightness" && mode == "remove-green") {
            const auto value = option.value("on or off");
            if (value != "on" && value != "off") { printError("ArgumentInvalid", "--preserve-lightness requires on or off"); return 1; }
            greenOptions.preserveLightness = value == "on";
        } else {
            printError("ArgumentInvalid", "Unknown color argument: " + arg);
            return 1;
        }
    }

    if (!inputPath.has_value() || !outputPath.has_value()) {
        printError("ArgumentMissing", "color " + mode + " requires --input <image> and --output <image>");
        return 1;
    }

    if (mode == "remove-green" && (greenOptions.averageNeutral || greenOptions.preserveLightness) &&
        (photonstack::isFitsPath(*inputPath) || photonstack::isFitsPath(*outputPath))) {
        printError("ArgumentInvalid", "Green display styling requires non-FITS input and output");
        return 1;
    }

    photonstack::ImageReadOptions displayReadOptions;
    displayReadOptions.raw.linearOutput = false;
    displayReadOptions.fits.maskNonFinitePixels = true;
    requireDistinctOutput(*outputPath, {inputPath});
    const photonstack::ImageCodec codec;
    const auto displayRead = codec.read(*inputPath, displayReadOptions);
    checkResult(displayRead);

    const photonstack::ColorAdjuster adjuster;
    const auto result =
        mode == "neutralize" ? adjuster.neutralizeBackground(displayRead.image, neutralizeOptions)
                             : (mode == "remove-green" ? adjuster.suppressGreenCast(displayRead.image, greenOptions)
                                                       : adjuster.adjustSaturation(displayRead.image, saturationOptions));
    checkResult(result);

    const bool scientificBridge = writeDisplayAdjustment(codec, *inputPath, *outputPath, displayRead.image, result.image);

    std::cout << "{\n"
              << "  \"type\": \"complete\",\n"
              << "  \"command\": \"color " << jsonEscape(mode) << "\",\n"
              << "  \"affectedPixels\": " << result.affectedPixels << ",\n"
              << "  \"valueDomain\": \"" << (scientificBridge ? "scientific-display-bridge" : "display")
              << "\",\n"
              << "  \"output\": \"" << jsonEscape(outputPath->string()) << "\"\n"
              << "}\n";
    return 0;
}

} // namespace photonstack::cli
