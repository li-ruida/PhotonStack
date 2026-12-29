#include "ImageCommands.hpp"
#include "CommandOutput.hpp"
#include "ImageCommandSupport.hpp"
#include "FitsExport.hpp"
#include "SpectralCalibrationCommand.hpp"
#include "photonstack/PhotonStackBridge.h"
#include "photonstack/Platform/PathEncoding.hpp"
#include "photonstack/FitsCodec.hpp"
#include "photonstack/ImageInspector.hpp"
#include "photonstack/ReviewRenderer.hpp"
#include <iostream>
#include <algorithm>
#include <cctype>
#include <chrono>
#include <cmath>
#include <sstream>
#include <utility>

namespace photonstack::cli {

namespace {
PhotonStackRawWhiteBalanceMode bridgeRawWhiteBalanceMode(photonstack::RawWhiteBalanceMode mode) {
    switch (mode) {
    case photonstack::RawWhiteBalanceMode::Auto:
        return PHOTONSTACK_RAW_WHITE_BALANCE_AUTO;
    case photonstack::RawWhiteBalanceMode::Daylight:
        return PHOTONSTACK_RAW_WHITE_BALANCE_DAYLIGHT;
    case photonstack::RawWhiteBalanceMode::Manual:
        return PHOTONSTACK_RAW_WHITE_BALANCE_MANUAL;
    case photonstack::RawWhiteBalanceMode::Camera:
    default:
        return PHOTONSTACK_RAW_WHITE_BALANCE_CAMERA;
    }
}

PhotonStackRawBlackLevelMode bridgeRawBlackLevelMode(photonstack::RawBlackLevelMode mode) {
    switch (mode) {
    case photonstack::RawBlackLevelMode::Auto:
        return PHOTONSTACK_RAW_BLACK_LEVEL_AUTO;
    case photonstack::RawBlackLevelMode::Manual:
        return PHOTONSTACK_RAW_BLACK_LEVEL_MANUAL;
    case photonstack::RawBlackLevelMode::Camera:
    default:
        return PHOTONSTACK_RAW_BLACK_LEVEL_CAMERA;
    }
}

PhotonStackRawDemosaicQuality bridgeRawDemosaicQuality(photonstack::RawDemosaicQuality quality) {
    switch (quality) {
    case photonstack::RawDemosaicQuality::Fast:
        return PHOTONSTACK_RAW_DEMOSAIC_FAST;
    case photonstack::RawDemosaicQuality::Balanced:
        return PHOTONSTACK_RAW_DEMOSAIC_BALANCED;
    case photonstack::RawDemosaicQuality::High:
    default:
        return PHOTONSTACK_RAW_DEMOSAIC_HIGH;
    }
}

PhotonStackCurveChannel bridgeCurveChannel(photonstack::CurveChannel channel) {
    switch (channel) {
    case photonstack::CurveChannel::Red:
        return PHOTONSTACK_CURVE_CHANNEL_RED;
    case photonstack::CurveChannel::Green:
        return PHOTONSTACK_CURVE_CHANNEL_GREEN;
    case photonstack::CurveChannel::Blue:
        return PHOTONSTACK_CURVE_CHANNEL_BLUE;
    case photonstack::CurveChannel::Luminance:
        return PHOTONSTACK_CURVE_CHANNEL_LUMINANCE;
    case photonstack::CurveChannel::RGB:
    default:
        return PHOTONSTACK_CURVE_CHANNEL_RGB;
    }
}

const char* bridgeImageReadBackendName(PhotonStackImageReadBackend backend) {
    switch (backend) {
    case PHOTONSTACK_IMAGE_READ_BACKEND_IMAGEIO:
        return "imageio";
    case PHOTONSTACK_IMAGE_READ_BACKEND_APPLE_RAW:
        return "apple-raw";
    case PHOTONSTACK_IMAGE_READ_BACKEND_FITS:
        return "fits";
    case PHOTONSTACK_IMAGE_READ_BACKEND_SYSTEM_RASTER:
        return "system-raster";
    case PHOTONSTACK_IMAGE_READ_BACKEND_LIBRAW:
        return "libraw";
    case PHOTONSTACK_IMAGE_READ_BACKEND_UNKNOWN:
    default:
        return "unknown";
    }
}

const char* fitsDecodeModeName(photonstack::FitsDecodeMode mode) {
    switch (mode) {
    case photonstack::FitsDecodeMode::Scientific:
        return "scientific";
    case photonstack::FitsDecodeMode::DisplayNormalized:
    default:
        return "display";
    }
}

bool parseFitsValuesArgument(const Arguments& args, std::size_t& index,
                             photonstack::FitsDecodeOptions& options) {
    const auto value = Option(args, index).value("display or scientific");
    if (value == "display") {
        options.mode = photonstack::FitsDecodeMode::DisplayNormalized;
    } else if (value == "scientific") {
        options.mode = photonstack::FitsDecodeMode::Scientific;
    } else {
        printError("ArgumentInvalid", "--fits-values must be display or scientific");
        return false;
    }
    return true;
}

} // namespace

int inspectImage(const std::string& path) {
    const photonstack::ImageInspector inspector;
    const auto result = inspector.inspect(platform::nativePath(path));

    if (!result.ok) {
        std::cerr << "{\n"
                  << "  \"type\": \"error\",\n"
                  << "  \"code\": \"" << jsonEscape(result.errorCode) << "\",\n"
                  << "  \"message\": \"" << jsonEscape(result.message) << "\",\n"
                  << "  \"path\": \"" << jsonEscape(result.metadata.path) << "\"\n"
                  << "}\n";
        return 1;
    }

    const auto& metadata = result.metadata;
    auto writeStringField = [](bool& first, const char* key, const std::string& value) {
        if (value.empty()) {
            return;
        }
        std::cout << (first ? "" : ",\n")
                  << "    \"" << key << "\": \"" << jsonEscape(value) << "\"";
        first = false;
    };
    auto writeUIntField = [](bool& first, const char* key, std::uint32_t value) {
        if (value == 0) {
            return;
        }
        std::cout << (first ? "" : ",\n")
                  << "    \"" << key << "\": " << value;
        first = false;
    };
    auto writeDoubleField = [](bool& first, const char* key, double value) {
        if (value <= 0.0) {
            return;
        }
        std::cout << (first ? "" : ",\n")
                  << "    \"" << key << "\": " << value;
        first = false;
    };

    std::cout << "{\n"
              << "  \"path\": \"" << jsonEscape(metadata.path) << "\",\n"
              << "  \"format\": \"" << photonstack::toString(metadata.format) << "\",\n"
              << "  \"width\": " << metadata.width << ",\n"
              << "  \"height\": " << metadata.height << ",\n"
              << "  \"channels\": " << metadata.channels << ",\n"
              << "  \"bitsPerChannel\": " << metadata.bitsPerChannel << ",\n"
              << "  \"metadata\": {\n";
    bool firstMetadataField = true;
    writeStringField(firstMetadataField, "cameraMake", metadata.cameraMake);
    writeStringField(firstMetadataField, "cameraModel", metadata.cameraModel);
    writeStringField(firstMetadataField, "lensModel", metadata.lensModel);
    writeStringField(firstMetadataField, "captureDate", metadata.captureDate);
    writeStringField(firstMetadataField, "colorModel", metadata.colorModel);
    writeStringField(firstMetadataField, "colorProfile", metadata.colorProfile);
    writeStringField(firstMetadataField, "rawDecoder", metadata.rawDecoder);
    writeStringField(firstMetadataField, "whiteBalance", metadata.whiteBalance);
    writeStringField(firstMetadataField, "exposureBias", metadata.exposureBias);
    writeDoubleField(firstMetadataField, "exposureTimeSeconds", metadata.exposureTimeSeconds);
    writeDoubleField(firstMetadataField, "fNumber", metadata.fNumber);
    writeDoubleField(firstMetadataField, "focalLengthMM", metadata.focalLengthMM);
    writeUIntField(firstMetadataField, "iso", metadata.iso);
    writeUIntField(firstMetadataField, "orientation", metadata.orientation);
    if (!firstMetadataField) {
        std::cout << "\n";
    }
    std::cout << "  }\n"
              << "}\n";
    return 0;
}

int convertImage(const Arguments& args, const std::string& commandName) {
    std::optional<std::filesystem::path> inputPath;
    std::optional<std::filesystem::path> outputPath;
    bool original = false, checkedExport = false;
    std::optional<std::string> preflight, approval;
    photonstack::ImageReadOptions readOptions;
    photonstack::ImageWriteOptions writeOptions;

    for (std::size_t i = 0; i < args.size(); ++i) {
        const auto& arg = args[i];
        const Option option(args, i);
        if (arg == "--input") {
            inputPath = option.image();
        } else if (arg == "--output") {
            outputPath = option.image();
        } else if (arg == "--fits-original") {
            original = true;
        } else if (arg == "--preflight-or-export" && !checkedExport) {
            checkedExport = true;
        } else if (arg == "--preflight" || arg == "--allow-clipping") {
            auto& value = arg == "--preflight" ? preflight : approval;
            if (value || i + 1 >= args.size() || args[i + 1].starts_with("--")) {
                printError("ArgumentInvalid", arg + " requires one value");
                return 1;
            }
            value = args[++i];
        } else if (arg == "--bit-depth") {
            const auto value = option.value("auto, 8, or 16");
            if (value == "auto") {
                writeOptions.bitDepth = photonstack::ImageWriteBitDepth::Auto;
            } else if (value == "8") {
                writeOptions.bitDepth = photonstack::ImageWriteBitDepth::Eight;
            } else if (value == "16") {
                writeOptions.bitDepth = photonstack::ImageWriteBitDepth::Sixteen;
            } else {
                printError("ArgumentInvalid", "--bit-depth must be auto, 8, or 16");
                return 1;
            }
        } else if (arg == "--color-space") {
            const auto value = option.value("srgb or linear-srgb");
            if (value == "srgb") {
                writeOptions.colorSpace = photonstack::ImageWriteColorSpace::SRGB;
            } else if (value == "linear-srgb") {
                writeOptions.colorSpace = photonstack::ImageWriteColorSpace::LinearSRGB;
            } else {
                printError("ArgumentInvalid", "--color-space must be srgb or linear-srgb");
                return 1;
            }
        } else if (arg == "--quality") {
            writeOptions.quality = option.number("a number from 0 to 1");
            if (writeOptions.quality < 0.0F || writeOptions.quality > 1.0F) {
                printError("ArgumentInvalid", "--quality must be between 0 and 1");
                return 1;
            }
        } else if (arg == "--fits-cfa-gains") {
            if (!parseCfaGains(args, i, readOptions.fits.cfaInterpolationGains)) return 1;
        } else if (arg == "--fits-demosaic") {
            readOptions.fits.demosaic = fitsDemosaic(i + 1 < args.size() ? args[++i] : "");
        } else if (arg == "--fits-debayer") {
            if (i + 1 >= args.size() || (args[i + 1] != "on" && args[i + 1] != "off")) {
                printError("ArgumentInvalid", "--fits-debayer requires on or off");
                return 1;
            }
            readOptions.fits.debayer = args[++i] == "on";
        } else if (arg == "--fits-values") {
            if (!parseFitsValuesArgument(args, i, readOptions.fits)) {
                return 1;
            }
        } else if (arg.rfind("--raw-", 0) == 0) {
            parseRawDecodeArgument(args, i, readOptions.raw);
        } else {
            printError("ArgumentInvalid", "Unknown convert argument: " + arg);
            return 1;
        }
    }

    if (!inputPath.has_value()) {
        printError("ArgumentMissing", commandName + " requires --input <image>");
        return 1;
    }
    if (checkedExport && (preflight || approval)) {
        printError("ArgumentInvalid", "--preflight-or-export cannot be combined with --preflight or --allow-clipping");
        return 1;
    }
    if (preflight) {
        if (outputPath || approval || preflight->find_first_not_of("abcdefghijklmnopqrstuvwxyz") != std::string::npos) {
            printError("ArgumentInvalid", "--preflight takes a raster extension without --output or --allow-clipping");
            return 1;
        }
        outputPath = "preflight." + *preflight; // Encoder selection only. Never opened.
    }
    if (!outputPath.has_value()) {
        printError("ArgumentMissing", commandName + " requires --output <image>");
        return 1;
    }
    if (!photonstack::isSupportedImageWritePath(*outputPath)) {
        printError("OutputFormatUnsupported", "Output image extension must be PNG, JPEG, HEIF, TIFF, or FITS");
        return 1;
    }
    const bool fitsOutput = photonstack::isFitsPath(*outputPath);
    const bool fitsInput = photonstack::isFitsPath(*inputPath);
    const bool scientific = fitsInput && readOptions.fits.mode == photonstack::FitsDecodeMode::Scientific;
    if ((preflight || approval || checkedExport) && (!scientific || fitsOutput)) {
        printError("ArgumentInvalid", "Clipping checks require --fits-values scientific, a FITS source and integer raster format");
        return 1;
    }
    if (original && (args.size() != 5 || !fitsInput || !fitsOutput || preflight)) {
        printError("ArgumentInvalid", "--fits-original requires only --input <image.fits> and --output <new.fits>");
        return 1;
    }
    if (!preflight && std::filesystem::exists(*outputPath) &&
        std::filesystem::exists(*inputPath) && std::filesystem::equivalent(*inputPath, *outputPath)) {
        printError("OutputPathInvalid", "Source and destination must be distinct files");
        return 1;
    }
    const auto version = fitsInput ? photonstack::regularFileVersion(*inputPath) : std::nullopt;
    if (version && (scientific || original) && photonstack::cli::isSavedSpectralProduct(*inputPath)) {
        printError("SpectralExportRequired", "Use spcc-export or spectral review to verify the saved SPCC package");
        return 1;
    }
    if (original) {
        try {
            auto sha = photonstack::cli::copyOriginalFits(*inputPath, *outputPath);
            std::cout << "{\"type\":\"complete\",\"command\":\"" << jsonEscape(commandName)
                      << "\",\"fitsTransfer\":\"original\",\"sourceSHA\":\"" << sha
                      << "\",\"output\":\"" << jsonEscape(outputPath->string()) << "\"}\n";
            return 0;
        } catch (const std::exception& error) {
            printError("FitsCopyFailed", error.what());
            return 1;
        }
    }
    readOptions.fits.maskNonFinitePixels = !fitsOutput;
    readOptions.fits.preferGray = scientific && fitsOutput;

    const photonstack::ImageCodec codec;
    std::string sha;
    const auto readResult = scientific && !fitsOutput && version
        ? photonstack::FitsCodec{}.readWithDigest(*inputPath, readOptions.fits, sha)
        : codec.read(*inputPath, readOptions);
    checkResult(readResult);

    bool reportOnly = preflight.has_value();
    std::ostringstream diagnostics;
    if (scientific && !fitsOutput) {
        const auto range = photonstack::measureIntegerExport(readResult.image, *outputPath, writeOptions);
        if (sha.empty() || !version || version != photonstack::regularFileVersion(*inputPath) || (approval && *approval != sha)) {
            printError("FitsSourceChanged", "Source changed. Run --preflight again before exporting");
            return 1;
        }
        // A safe export can use this verified decode. An unsafe one only
        // returns the original preflight report for a separate confirmation.
        if (checkedExport && range.needsConfirmation()) reportOnly = true;
        if (!reportOnly && (!range.visible || (range.needsConfirmation() && !approval))) {
            printError("FitsRangeUnsafe", !range.visible ? "No visible pixels remain at this bit depth" :
                std::to_string(range.clipped) + "/" + std::to_string(range.covered) +
                " covered pixels clip, " + std::to_string(range.nearWhite) + " near white, " +
                std::to_string(range.nearBlack) + " near black. Use review-preview, or run --preflight and confirm with --allow-clipping <sourceSHA>");
            return 1;
        }
        diagnostics << "  \"fitsTransfer\":\"direct\",\"sourceSHA\":\"" << sha << "\",\n"
                    << "  \"range\":" << photonstack::cli::rangeJSON(range) << ",\n"
                    << "  \"clippingApproved\":" << (approval ? "true" : "false") << ",\n";
    }
    if (!reportOnly) {
        photonstack::ImageWriteResult writeResult;
        if (scientific && (fitsOutput || checkedExport)) {
            try {
                photonstack::cli::NewOutputFile publication(*outputPath);
                if (fitsOutput) {
                    const auto exported = photonstack::writeSameGridFits(readResult.image, *inputPath, publication.file(),
                                                                         readOptions.fits.debayer);
                    writeResult = exported.result;
                    diagnostics << "  \"fitsTransfer\":\"same-grid\",\"wcs\":\"" << exported.wcs
                                << "\",\"unit\":\"" << jsonEscape(exported.unit)
                                << "\",\"planes\":" << exported.channels << ",\"primaryOnly\":true,\n";
                } else {
                    writeResult = codec.write(readResult.image, publication.file(), writeOptions);
                }
                if (writeResult.ok) {
                    if (!version || version != photonstack::regularFileVersion(*inputPath))
                        throw std::runtime_error("FITS source changed during conversion");
                    publication.publish();
                }
            } catch (const std::exception& error) {
                printError("FitsExportFailed", error.what());
                return 1;
            }
        } else {
            if (fitsOutput) diagnostics << "  \"fitsTransfer\":\"reencoded\",\"wcs\":\"not-transferred\",\"primaryOnly\":true,\n";
            writeResult = codec.write(readResult.image, *outputPath, writeOptions);
        }
        checkResult(writeResult);
    }

    const auto bitDepthName = [&writeOptions, &outputPath, fitsOutput]() {
        if (fitsOutput) {
            return std::string("32");
        }
        switch (photonstack::effectiveImageWriteBitDepth(*outputPath, writeOptions)) {
        case photonstack::ImageWriteBitDepth::Auto:
            return std::string("auto");
        case photonstack::ImageWriteBitDepth::Eight:
            return std::string("8");
        case photonstack::ImageWriteBitDepth::Sixteen:
            return std::string("16");
        }
        return std::string("auto");
    }();
    const bool linearOutput = fitsOutput ? !(scientific && readResult.image.colorEncoding == photonstack::ColorEncoding::SRGB)
                                         : writeOptions.colorSpace == photonstack::ImageWriteColorSpace::LinearSRGB;
    const auto colorSpaceName = linearOutput
                                    ? "linear-srgb"
                                    : "srgb";
    const auto sampleTypeName = fitsOutput ? "float" : "unsigned-integer";
    const auto nonFiniteHandlingName = readOptions.fits.mode == photonstack::FitsDecodeMode::DisplayNormalized
                                           ? "display-zero"
                                           : (readOptions.fits.maskNonFinitePixels ? "mask" : "preserve");
    auto outputExtension = outputPath->extension().string();
    std::transform(outputExtension.begin(), outputExtension.end(), outputExtension.begin(),
                   [](unsigned char value) { return static_cast<char>(std::tolower(value)); });
    const auto alphaHandlingName = outputExtension == ".jpg" || outputExtension == ".jpeg"
                                       ? "flatten-black"
                                       : "preserve";

    std::cout << "{\n"
              << "  \"type\": \"complete\",\n"
              << "  \"command\": \"" << jsonEscape(commandName) << "\",\n"
              << diagnostics.str()
              << "  \"width\": " << readResult.image.width << ",\n"
              << "  \"height\": " << readResult.image.height << ",\n"
              << "  \"decodeBackend\": \"" << photonstack::imageReadBackendName(readResult.backend) << "\",\n"
              << "  \"decodeFallback\": " << (readResult.usedFallback ? "true" : "false") << ",\n"
              << "  \"decodeFallbackCode\": \"" << jsonEscape(readResult.fallbackErrorCode) << "\",\n"
              << "  \"decodeFallbackMessage\": \"" << jsonEscape(readResult.fallbackMessage) << "\",\n"
              << "  \"bitDepth\": \"" << bitDepthName << "\",\n"
              << "  \"sampleType\": \"" << sampleTypeName << "\",\n"
              << "  \"colorSpace\": \"" << colorSpaceName << "\",\n"
              << "  \"alphaHandling\": \"" << alphaHandlingName << "\",\n"
              << "  \"fitsValues\": \"" << fitsDecodeModeName(readOptions.fits.mode) << "\",\n"
              << "  \"nonFiniteHandling\": \"" << nonFiniteHandlingName << "\",\n"
              << "  \"quality\": " << writeOptions.quality << ",\n"
              << "  \"rawWhiteBalance\": \"" << rawWhiteBalanceName(readOptions.raw.whiteBalanceMode) << "\",\n"
              << "  \"rawTemperature\": " << readOptions.raw.manualWhiteBalanceTemperature << ",\n"
              << "  \"rawTint\": " << readOptions.raw.manualWhiteBalanceTint << ",\n"
              << "  \"rawExposureBias\": " << readOptions.raw.exposureBias << ",\n"
              << "  \"rawBlackLevel\": \"" << rawBlackLevelName(readOptions.raw.blackLevelMode) << "\",\n"
              << "  \"rawBlackValue\": " << readOptions.raw.manualBlackLevel << ",\n"
              << "  \"rawDemosaic\": \"" << rawDemosaicName(readOptions.raw.demosaicQuality) << "\",\n"
              << "  \"rawLinear\": " << (readOptions.raw.linearOutput ? "true" : "false") << ",\n"
              << (reportOnly ? "  \"preflight\":true\n" : "  \"output\":\"" + jsonEscape(outputPath->string()) + "\"\n")
              << "}\n";
    return 0;
}

int adjustRawPreviewImage(const Arguments& args) {
    std::optional<std::filesystem::path> inputPath;
    std::optional<std::filesystem::path> outputPath;
    photonstack::RawDecodeOptions rawOptions;

    for (std::size_t i = 0; i < args.size(); ++i) {
        const auto& arg = args[i];
        const Option option(args, i);
        if (arg == "--input") {
            inputPath = option.image();
        } else if (arg == "--output") {
            outputPath = option.image();
        } else if (arg.rfind("--raw-", 0) == 0) {
            parseRawDecodeArgument(args, i, rawOptions);
        } else {
            printError("ArgumentInvalid", "Unknown raw adjust argument: " + arg);
            return 1;
        }
    }

    if (!inputPath.has_value()) {
        printError("ArgumentMissing", "raw adjust requires --input <image>");
        return 1;
    }
    if (!outputPath.has_value()) {
        printError("ArgumentMissing", "raw adjust requires --output <image>");
        return 1;
    }

    requireDistinctOutput(*outputPath, {inputPath});
    const photonstack::ImageCodec codec;
    auto readResult = codec.read(*inputPath);
    checkResult(readResult);

    photonstack::applyRawDecodeOptions(readResult.image, rawOptions);
    const auto writeResult = codec.write(readResult.image, *outputPath);
    checkResult(writeResult);

    std::cout << "{\n"
              << "  \"type\": \"complete\",\n"
              << "  \"command\": \"raw adjust\",\n"
              << "  \"width\": " << readResult.image.width << ",\n"
              << "  \"height\": " << readResult.image.height << ",\n"
              << "  \"rawWhiteBalance\": \"" << rawWhiteBalanceName(rawOptions.whiteBalanceMode) << "\",\n"
              << "  \"rawTemperature\": " << rawOptions.manualWhiteBalanceTemperature << ",\n"
              << "  \"rawTint\": " << rawOptions.manualWhiteBalanceTint << ",\n"
              << "  \"rawExposureBias\": " << rawOptions.exposureBias << ",\n"
              << "  \"rawBlackLevel\": \"" << rawBlackLevelName(rawOptions.blackLevelMode) << "\",\n"
              << "  \"rawBlackValue\": " << rawOptions.manualBlackLevel << ",\n"
              << "  \"rawDemosaic\": \"" << rawDemosaicName(rawOptions.demosaicQuality) << "\",\n"
              << "  \"rawLinear\": " << (rawOptions.linearOutput ? "true" : "false") << ",\n"
              << "  \"output\": \"" << jsonEscape(outputPath->string()) << "\"\n"
              << "}\n";
    return 0;
}

// Full-resolution screening preview. Keep the previous sRGB/16-bit display
// transfer in memory, avoiding a TIFF round trip and PNG compression.
int reviewPreviewImage(const Arguments& args) {
    bool sixteen = false;
    auto coverage = photonstack::ReviewCoverage::Keep;
    using photonstack::StructureTransfer;
    std::optional<StructureTransfer> transfer;
    std::optional<std::filesystem::path> inputPath, outputPath;
    std::string mode = "auto";
    photonstack::ImageReadOptions readOptions;
    readOptions.fits.debayer = true;
    readOptions.fits.demosaic = photonstack::FitsDemosaic::Malvar;
    for (std::size_t i = 0; i < args.size(); ++i) {
        const auto& arg = args[i];
        const Option option(args, i);
        if (arg == "--fits-cfa-gains") {
            if (!parseCfaGains(args, i, readOptions.fits.cfaInterpolationGains)) return 1;
            continue;
        }
        if (arg.starts_with("--raw-")) {
            parseRawDecodeArgument(args, i, readOptions.raw);
            continue;
        }
        if (arg != "--input" && arg != "--output" && arg != "--fits-debayer" && arg != "--fits-demosaic" &&
            arg != "--fits-preview" && arg != "--preview-depth" && arg != "--render-version" && arg != "--trim-coverage") {
            printError("ArgumentInvalid", "Unknown review-preview argument: " + arg); return 1;
        }
        const auto& value = option.value();
        if (arg == "--input") inputPath = value;
        else if (arg == "--output") outputPath = value;
        else if (arg == "--render-version") {
            if (transfer || (value != "2" && value != "3" && value != "4")) {
                printError("ArgumentInvalid", "--render-version accepts a single structure version, 2, 3 or 4"); return 1;
            }
            transfer = value == "2" ? StructureTransfer::Legacy :
                       value == "3" ? StructureTransfer::Aperture : StructureTransfer::Clarity;
        }
        else if (arg == "--trim-coverage") {
            if (value != "full" || coverage != photonstack::ReviewCoverage::Keep) {
                printError("ArgumentInvalid", "--trim-coverage accepts only one value, full"); return 1;
            }
            coverage = photonstack::ReviewCoverage::TrimFull;
        }
        else if (arg == "--preview-depth") {
            if (value != "8" && value != "16") { printError("ArgumentInvalid", "--preview-depth requires 8 or 16"); return 1; }
            sixteen = value == "16";
        }
        else if (arg == "--fits-preview") {
            if (value != "auto" && value != "neutral" && value != "linear" && value != "structure" &&
                value != "spectral" && value != "spectral-structure") {
                printError("ArgumentInvalid", "--fits-preview requires auto, neutral, linear, structure, spectral or spectral-structure"); return 1;
            }
            mode = value;
        }
        else if (arg == "--fits-debayer") {
            if (value != "on" && value != "off") { printError("ArgumentInvalid", "--fits-debayer requires on or off"); return 1; }
            readOptions.fits.debayer = value == "on";
        } else {
            readOptions.fits.demosaic = fitsDemosaic(value);
        }
    }
    if (!inputPath || !outputPath) { printError("ArgumentMissing", "review-preview requires --input and --output"); return 1; }
    if (outputPath->extension() != ".tiff" && outputPath->extension() != ".tif") {
        printError("ArgumentInvalid", "review-preview output must be a new TIFF"); return 1;
    }
    std::error_code statusError;
    const auto status = std::filesystem::symlink_status(*outputPath, statusError);
    if (std::filesystem::exists(status) || std::filesystem::is_symlink(status)) {
        printError("OutputExists", "Review preview cannot replace an existing file"); return 1;
    }
    const auto started = std::chrono::steady_clock::now();
    const photonstack::ImageCodec codec;
    using photonstack::ReviewMode;
    const bool fits = photonstack::isFitsPath(*inputPath);
    photonstack::ImageBuffer image;
    ReviewMode policy;
    std::string calibration;
    if (mode == "spectral" || mode == "spectral-structure") {
        try {
            auto input = photonstack::cli::readSpectralReviewInput(*inputPath);
            image = std::move(input.image);
            calibration = std::move(input.calibrationJSON);
            policy = mode == "spectral-structure" ? ReviewMode::SpectralStructure : ReviewMode::Spectral;
        } catch (const std::exception& e) {
            printError("SpectralInputInvalid", e.what());
            return 1;
        }
    } else {
        if (mode == "structure" && !fits) {
            printError("StructureInputInvalid", "Structure stretch requires a linear RGB FITS");
            return 1;
        }
        if (mode == "structure" && photonstack::cli::isSavedSpectralProduct(*inputPath)) {
            printError("SpectralInputInvalid", "Use spectral-structure to verify the saved SPCC calibration");
            return 1;
        }
        if ((mode == "neutral" || mode == "structure") && fits) {
            readOptions.fits.maskNonFinitePixels = true;
            readOptions.fits.mode = photonstack::FitsDecodeMode::Scientific;
        }
        auto input = codec.read(*inputPath, readOptions);
        checkResult(input);
        image = std::move(input.image);
        policy = !fits ? ReviewMode::Auto :
            image.colorEncoding == photonstack::ColorEncoding::SRGB ? ReviewMode::Saved :
            mode == "structure" ? ReviewMode::Structure :
            mode == "neutral" ? ReviewMode::Neutral : mode == "linear" ? ReviewMode::Unstretched : ReviewMode::Auto;
    }
    const auto decoded = std::chrono::steady_clock::now();
    if (transfer && policy != ReviewMode::Structure && policy != ReviewMode::SpectralStructure) {
        printError("ArgumentInvalid", "--render-version requires structure or spectral-structure on linear FITS");
        return 1;
    }
    auto result = photonstack::ReviewRenderer().render(std::move(image), policy, coverage,
                                                       transfer.value_or(photonstack::currentStructureTransfer));
    checkResult(result);
    const auto& stellar = result.diagnostics;
    const char* applied = stellar.appliedMode == ReviewMode::Saved ? "saved" :
        stellar.appliedMode == ReviewMode::Unstretched ? "linear" :
        stellar.appliedMode == ReviewMode::Spectral ? "spectral" :
        stellar.appliedMode == ReviewMode::Structure ? "structure" :
        stellar.appliedMode == ReviewMode::SpectralStructure ? "spectral-structure" :
        stellar.appliedMode == ReviewMode::Neutral ? "neutral" : "auto";
    const auto stretched = std::chrono::steady_clock::now();
    photonstack::ImageWriteOptions writeOptions;
    writeOptions.bitDepth = sixteen || !stellar.stretched ? photonstack::ImageWriteBitDepth::Sixteen : photonstack::ImageWriteBitDepth::Eight;
    const auto written = codec.write(result.image, *outputPath, writeOptions);
    checkResult(written);
    const auto writtenAt = std::chrono::steady_clock::now();
    const auto milliseconds = [](auto from, auto to) { return std::chrono::duration<double, std::milli>(to - from).count(); };
    std::cout << "{\"type\":\"complete\",\"command\":\"review-preview\",\"width\":" << result.image.width
              << ",\"hasIncompleteCoverage\":" << (result.hasIncompleteCoverage ? "true" : "false");
    if (!calibration.empty())
        std::cout << ",\"spcc\":" << calibration;
    if (const auto& crop = result.coverageCrop) {
        std::cout << ",\"coverageCrop\":{\"x\":" << crop->x << ",\"y\":" << crop->y
                  << ",\"width\":" << crop->width << ",\"height\":" << crop->height << "}";
    }
    std::cout << ",\"appliedMode\":\"" << applied << "\",\"renderVersion\":" << stellar.version
              << ",\"stretched\":" << (stellar.stretched?"true":"false")
              << ",\"skyModel\":\"" << (stellar.spatialSky?"spatial":stellar.neutral?"constant":"none") << "\""
              << ",\"skyCells\":" << stellar.skyCells << ",\"colorConfidence\":" << stellar.confidence
              << ",\"stellarReferences\":" << stellar.references << ",\"stellarCorrections\":" << stellar.corrected
              << ",\"stellarGains\":[" << stellar.gain[0] << ",1," << stellar.gain[2] << "]"
              << ",\"redShift\":[" << stellar.shiftX[0] << "," << stellar.shiftY[0] << "]"
              << ",\"blueShift\":[" << stellar.shiftX[2] << "," << stellar.shiftY[2] << "]"
              << ",\"height\":" << result.image.height << ",\"output\":\"" << jsonEscape(outputPath->string()) << "\",\"timingsMilliseconds\":{\"decode\":" << milliseconds(started, decoded)
              << ",\"displayTransfer\":" << stellar.transferMilliseconds
              << ",\"stretch\":" << stellar.stretchMilliseconds
              << ",\"write\":" << milliseconds(stretched, writtenAt) << "}}\n";
    return 0;
}

int previewImage(const Arguments& args) {
    // argv and the C bridge both use UTF-8. Keep these as bytes, avoiding
    // a narrow filesystem path round trip through the Windows locale.
    std::optional<std::string> inputPath, outputPath;
    photonstack::ImageReadOptions readOptions;
    std::uint32_t width = 1600;
    std::optional<std::uint32_t> fitHeight;
    photonstack::CurvesOptions curveOptions;
    bool applyCurve = false;

    for (std::size_t i = 0; i < args.size(); ++i) {
        const auto& arg = args[i];
        const Option option(args, i);
        if (arg == "--input") {
            inputPath = option.image();
        } else if (arg == "--output") {
            outputPath = option.image();
        } else if (arg == "--width") {
            width = option.integer();
        } else if (arg == "--fit-height") {
            fitHeight = option.integer();
        } else if (arg == "--curve-points") {
            if (i + 1 >= args.size()) {
                printError("ArgumentMissing", "--curve-points requires input:output pairs");
                return 1;
            }
            const auto parsed = parseCurvePoints(args[++i]);
            if (!parsed.has_value()) {
                printError("ArgumentInvalid", "--curve-points must look like 0:0,0.5:0.6,1:1");
                return 1;
            }
            curveOptions.points = parsed->points;
            applyCurve = true;
        } else if (arg == "--curve-channel") {
            if (i + 1 >= args.size()) {
                printError("ArgumentMissing", "--curve-channel requires rgb, red, green, blue, or luminance");
                return 1;
            }
            const auto parsed = parseCurveChannel(args[++i]);
            if (!parsed.has_value()) {
                printError("ArgumentInvalid", "--curve-channel must be rgb, red, green, blue, or luminance");
                return 1;
            }
            curveOptions.channel = *parsed;
            applyCurve = true;
        } else if (arg.rfind("--raw-", 0) == 0) {
            parseRawDecodeArgument(args, i, readOptions.raw);
        } else {
            printError("ArgumentInvalid", "Unknown preview argument: " + arg);
            return 1;
        }
    }

    if (!inputPath.has_value()) {
        printError("ArgumentMissing", "preview requires --input <image>");
        return 1;
    }
    if (!outputPath.has_value()) {
        printError("ArgumentMissing", "preview requires --output <image>");
        return 1;
    }
    requireDistinctOutput(platform::nativePath(*outputPath), {platform::nativePath(*inputPath)});
    if (fitHeight) {
        if (!width || !*fitHeight) {
            printError("ArgumentInvalid", "Preview bounds must be positive");
            return 1;
        }
        const auto info = ImageInspector{}.inspect(platform::nativePath(*inputPath));
        if (!info.ok) {
            printError(info.errorCode, info.message);
            return 1;
        }
        if (!info.metadata.width || !info.metadata.height) {
            printError("ImageDimensionsInvalid", "Cannot fit a preview without source dimensions");
            return 1;
        }
        const auto fit = std::uint64_t(*fitHeight) * info.metadata.width / info.metadata.height;
        width = std::max<std::uint64_t>(1, std::min<std::uint64_t>({width, info.metadata.width, fit}));
    }
    PhotonStackCurvePreviewRequest request = photonstack_default_curve_preview_request();
    request.width = width;
    request.rawWhiteBalanceMode = bridgeRawWhiteBalanceMode(readOptions.raw.whiteBalanceMode);
    request.rawManualWhiteBalanceTemperature = readOptions.raw.manualWhiteBalanceTemperature;
    request.rawManualWhiteBalanceTint = readOptions.raw.manualWhiteBalanceTint;
    request.rawExposureBias = readOptions.raw.exposureBias;
    request.rawBlackLevelMode = bridgeRawBlackLevelMode(readOptions.raw.blackLevelMode);
    request.rawManualBlackLevel = readOptions.raw.manualBlackLevel;
    request.rawDemosaicQuality = bridgeRawDemosaicQuality(readOptions.raw.demosaicQuality);
    request.rawLinearOutput = readOptions.raw.linearOutput ? 1 : 0;
    request.curveChannel = bridgeCurveChannel(curveOptions.channel);
    std::vector<PhotonStackCurvePoint> bridgeCurvePoints;
    if (applyCurve) {
        bridgeCurvePoints.reserve(curveOptions.points.size());
        for (const auto& point : curveOptions.points) {
            bridgeCurvePoints.push_back(PhotonStackCurvePoint{
                .input = point.input,
                .output = point.output,
            });
        }
        request.curvePoints = bridgeCurvePoints.data();
        request.curvePointCount = bridgeCurvePoints.size();
    }
    char fallbackErrorCode[256] = {};
    char fallbackErrorMessage[1024] = {};
    char errorBuffer[1024] = {};
    const auto result = photonstack_curve_preview_path(
        inputPath->c_str(),
        outputPath->c_str(),
        request,
        fallbackErrorCode,
        sizeof(fallbackErrorCode),
        fallbackErrorMessage,
        sizeof(fallbackErrorMessage),
        errorBuffer,
        sizeof(errorBuffer)
    );
    if (!result.ok) {
        printError("PreviewBridgeFailed", errorBuffer[0] == '\0' ? "preview bridge failed" : errorBuffer);
        return 1;
    }

    std::cout << "{\n"
              << "  \"type\": \"complete\",\n"
              << "  \"command\": \"preview\",\n"
              << "  \"width\": " << result.width << ",\n"
              << "  \"height\": " << result.height << ",\n"
              << "  \"decodedWidth\": " << result.decodedWidth << ",\n"
              << "  \"decodedHeight\": " << result.decodedHeight << ",\n"
              << "  \"decodeBackend\": \"" << bridgeImageReadBackendName(result.backend) << "\",\n"
              << "  \"decodeFallback\": " << (result.usedFallback ? "true" : "false") << ",\n"
              << "  \"decodeFallbackCode\": \"" << jsonEscape(fallbackErrorCode) << "\",\n"
              << "  \"decodeFallbackMessage\": \"" << jsonEscape(fallbackErrorMessage) << "\",\n"
              << "  \"rawWhiteBalance\": \"" << rawWhiteBalanceName(readOptions.raw.whiteBalanceMode) << "\",\n"
              << "  \"rawTemperature\": " << readOptions.raw.manualWhiteBalanceTemperature << ",\n"
              << "  \"rawTint\": " << readOptions.raw.manualWhiteBalanceTint << ",\n"
              << "  \"rawExposureBias\": " << readOptions.raw.exposureBias << ",\n"
              << "  \"rawBlackLevel\": \"" << rawBlackLevelName(readOptions.raw.blackLevelMode) << "\",\n"
              << "  \"rawBlackValue\": " << readOptions.raw.manualBlackLevel << ",\n"
              << "  \"rawDemosaic\": \"" << rawDemosaicName(readOptions.raw.demosaicQuality) << "\",\n"
              << "  \"rawLinear\": " << (readOptions.raw.linearOutput ? "true" : "false") << ",\n"
              << "  \"curveApplied\": " << (applyCurve ? "true" : "false") << ",\n"
              << "  \"curveChannel\": \"" << curveChannelName(curveOptions.channel) << "\",\n"
              << "  \"output\": \"" << jsonEscape(*outputPath) << "\"\n"
              << "}\n";
    return 0;
}

int cropImage(const Arguments& args) {
    std::optional<std::filesystem::path> inputPath;
    std::optional<std::filesystem::path> outputPath;
    std::optional<std::uint32_t> cropX;
    std::optional<std::uint32_t> cropY;
    std::optional<std::uint32_t> cropWidth;
    std::optional<std::uint32_t> cropHeight;
    std::optional<float> aspectRatio;
    float margin = 0.0F;

    for (std::size_t i = 0; i < args.size(); ++i) {
        const auto& arg = args[i];
        const Option option(args, i);
        if (arg == "--input") {
            inputPath = option.image();
        } else if (arg == "--output") {
            outputPath = option.image();
        } else if (arg == "--x") {
            cropX = option.integer();
        } else if (arg == "--y") {
            cropY = option.integer();
        } else if (arg == "--width") {
            cropWidth = option.integer();
        } else if (arg == "--height") {
            cropHeight = option.integer();
        } else if (arg == "--aspect") {
            const auto value = option.value("a value like 16:9");
            const auto separator = value.find(':');
            if (separator == std::string::npos) {
                printError("ArgumentInvalid", "--aspect must look like 16:9");
                return 1;
            }
            try {
                const float aspectWidth = parseFiniteFloat(value.substr(0, separator));
                const float aspectHeight = parseFiniteFloat(value.substr(separator + 1));
                if (aspectWidth <= 0.0F || aspectHeight <= 0.0F) {
                    printError("ArgumentInvalid", "--aspect values must be positive");
                    return 1;
                }
                aspectRatio = aspectWidth / aspectHeight;
            } catch (const std::exception&) {
                printError("ArgumentInvalid", "--aspect must contain numeric values");
                return 1;
            }
        } else if (arg == "--margin") {
            margin = option.number("a number from 0 through 0.45");
            if (margin < 0.0F || margin > 0.45F) {
                printError("ArgumentInvalid", "--margin must be in [0, 0.45]");
                return 1;
            }
        } else {
            printError("ArgumentInvalid", "Unknown crop argument: " + arg);
            return 1;
        }
    }

    if (!inputPath.has_value() || !outputPath.has_value()) {
        printError("ArgumentMissing", "crop requires --input <image> and --output <image>");
        return 1;
    }

    requireDistinctOutput(*outputPath, {inputPath});
    const photonstack::ImageCodec codec;
    const auto readResult = codec.read(*inputPath, scientificFitsReadOptions());
    checkResult(readResult);

    const auto& input = readResult.image;
    std::uint32_t x = cropX.value_or(0);
    std::uint32_t y = cropY.value_or(0);
    std::uint32_t width = cropWidth.value_or(input.width);
    std::uint32_t height = cropHeight.value_or(input.height);

    if (aspectRatio.has_value() && (!cropWidth.has_value() || !cropHeight.has_value())) {
        const auto requestedMarginX = static_cast<std::uint32_t>(
            std::round(static_cast<float>(input.width) * margin)
        );
        const auto requestedMarginY = static_cast<std::uint32_t>(
            std::round(static_cast<float>(input.height) * margin)
        );
        const auto marginX = std::min(requestedMarginX, (input.width - 1U) / 2U);
        const auto marginY = std::min(requestedMarginY, (input.height - 1U) / 2U);
        const std::uint32_t innerWidth = input.width - marginX * 2U;
        const std::uint32_t innerHeight = input.height - marginY * 2U;
        const float innerRatio = static_cast<float>(innerWidth) / static_cast<float>(innerHeight);
        if (innerRatio > *aspectRatio) {
            height = innerHeight;
            width = static_cast<std::uint32_t>(std::round(static_cast<float>(height) * *aspectRatio));
            x = marginX + (innerWidth - width) / 2U;
            y = marginY;
        } else {
            width = innerWidth;
            height = static_cast<std::uint32_t>(std::round(static_cast<float>(width) / *aspectRatio));
            x = marginX;
            y = marginY + (innerHeight - height) / 2U;
        }
    }

    if (width == 0 || height == 0 || x >= input.width || y >= input.height ||
        width > input.width - x || height > input.height - y) {
        printError("ArgumentInvalid", "Crop rectangle must fit inside the input image");
        return 1;
    }

    photonstack::ImageBuffer output;
    output.width = width;
    output.height = height;
    output.channels = input.channels;
    output.format = input.format;
    output.colorEncoding = input.colorEncoding;
    output.sourceBitsPerChannel = input.sourceBitsPerChannel;
    output.pixels.assign(output.sampleCount(), 0.0F);
    for (std::uint32_t row = 0; row < height; ++row) {
        const auto sourceOffset = (static_cast<std::size_t>(y + row) * input.width + x) * input.channels;
        const auto outputOffset = static_cast<std::size_t>(row) * width * output.channels;
        std::copy_n(input.pixels.begin() + static_cast<std::ptrdiff_t>(sourceOffset),
                    static_cast<std::size_t>(width) * input.channels,
                    output.pixels.begin() + static_cast<std::ptrdiff_t>(outputOffset));
    }

    const auto writeResult = codec.write(output, *outputPath);
    checkResult(writeResult);
    std::cout << "{\n"
              << "  \"type\": \"complete\",\n"
              << "  \"command\": \"crop\",\n"
              << "  \"x\": " << x << ",\n"
              << "  \"y\": " << y << ",\n"
              << "  \"width\": " << width << ",\n"
              << "  \"height\": " << height << ",\n"
              << "  \"output\": \"" << jsonEscape(outputPath->string()) << "\"\n"
              << "}\n";
    return 0;
}

} // namespace photonstack::cli
