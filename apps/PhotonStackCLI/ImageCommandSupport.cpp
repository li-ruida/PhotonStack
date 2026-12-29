#include "ImageCommandSupport.hpp"
#include "CommandOutput.hpp"
#include "photonstack/FitsCodec.hpp"
#include "photonstack/FileDigest.hpp"
#include "photonstack/RawCodec.hpp"
#include "photonstack/Platform/PathEncoding.hpp"
#include <algorithm>
#include <cctype>

namespace photonstack::cli {

void requireDistinctOutput(const std::filesystem::path& output,
                           std::initializer_list<std::optional<std::filesystem::path>> sources,
                           std::span<const std::filesystem::path> frames) {
    namespace fs = std::filesystem;
    std::error_code error;
    const auto status = fs::symlink_status(output, error);
    if (status.type() == fs::file_type::not_found) return;
    if (error) throw CommandError{"OutputPathInvalid", error.message()};
    // Equivalent compares file identities, including hard links and paths
    // reached via directory symlinks. Never assume a failed check is safe.
    const auto check = [&](const fs::path& input) {
        if (input.empty()) return;
        if (input == output || fs::equivalent(input, output, error))
            throw CommandError{"OutputConflictsWithInput", "Output would overwrite an input: " + platform::utf8Path(input)};
        if (error) throw CommandError{"OutputPathInvalid", "Cannot verify file identity: " + error.message()};
    };
    for (const auto& source : sources) if (source) check(*source);
    for (const auto& frame : frames) check(frame);
}

photonstack::ImageReadOptions scientificFitsReadOptions() {
    photonstack::ImageReadOptions options;
    options.fits.mode = photonstack::FitsDecodeMode::Scientific;
    options.fits.maskNonFinitePixels = true;
    return options;
}

bool parseCfaGains(const Arguments& args, std::size_t& index, std::array<float, 3>& gains) {
    if (index + 1 >= args.size()) { printError("ArgumentMissing", "--fits-cfa-gains requires r,g,b"); return false; }
    const std::string value=args[++index];
    std::vector<float> parts;
    try {
        std::size_t begin=0;
        while (true) {
            const auto comma=value.find(',',begin);
            parts.push_back(parseFiniteFloat(value.substr(begin,comma==std::string::npos?comma:comma-begin)));
            if(comma==std::string::npos) break;
            begin=comma+1;
        }
    } catch (...) { parts.clear(); }
    if(parts.size()!=3 || std::any_of(parts.begin(),parts.end(),[](float v){return v<=0 || v>20;})) {
        printError("ArgumentInvalid", "--fits-cfa-gains requires three finite positive gains at most 20"); return false;
    }
    std::copy(parts.begin(),parts.end(),gains.begin());return true;
}

std::optional<photonstack::CurvesOptions> parseCurvePoints(const std::string& value) {
    photonstack::CurvesOptions options;
    options.points.clear();
    std::size_t start = 0;
    while (start < value.size()) {
        const auto comma = value.find(',', start);
        const auto token = value.substr(start, comma == std::string::npos ? std::string::npos : comma - start);
        const auto colon = token.find(':');
        if (colon == std::string::npos) {
            return std::nullopt;
        }
        try {
            options.points.push_back({
                .input = parseFiniteFloat(token.substr(0, colon)),
                .output = parseFiniteFloat(token.substr(colon + 1)),
            });
        } catch (const std::exception&) {
            return std::nullopt;
        }
        if (comma == std::string::npos) {
            break;
        }
        start = comma + 1;
    }
    return options;
}

std::optional<photonstack::CurveChannel> parseCurveChannel(const std::string& value) {
    if (value == "rgb") {
        return photonstack::CurveChannel::RGB;
    }
    if (value == "red") {
        return photonstack::CurveChannel::Red;
    }
    if (value == "green") {
        return photonstack::CurveChannel::Green;
    }
    if (value == "blue") {
        return photonstack::CurveChannel::Blue;
    }
    if (value == "luminance") {
        return photonstack::CurveChannel::Luminance;
    }
    return std::nullopt;
}

std::string curveChannelName(photonstack::CurveChannel channel) {
    switch (channel) {
    case photonstack::CurveChannel::RGB:
        return "rgb";
    case photonstack::CurveChannel::Red:
        return "red";
    case photonstack::CurveChannel::Green:
        return "green";
    case photonstack::CurveChannel::Blue:
        return "blue";
    case photonstack::CurveChannel::Luminance:
        return "luminance";
    }
    return "rgb";
}

std::string rawWhiteBalanceName(photonstack::RawWhiteBalanceMode mode) {
    switch (mode) {
    case photonstack::RawWhiteBalanceMode::Auto:
        return "auto";
    case photonstack::RawWhiteBalanceMode::Daylight:
        return "daylight";
    case photonstack::RawWhiteBalanceMode::Manual:
        return "manual";
    case photonstack::RawWhiteBalanceMode::Camera:
    default:
        return "camera";
    }
}

std::string rawBlackLevelName(photonstack::RawBlackLevelMode mode) {
    switch (mode) {
    case photonstack::RawBlackLevelMode::Auto:
        return "auto";
    case photonstack::RawBlackLevelMode::Manual:
        return "manual";
    case photonstack::RawBlackLevelMode::Camera:
    default:
        return "camera";
    }
}

std::string rawDemosaicName(photonstack::RawDemosaicQuality quality) {
    switch (quality) {
    case photonstack::RawDemosaicQuality::Fast:
        return "fast";
    case photonstack::RawDemosaicQuality::High:
        return "high";
    case photonstack::RawDemosaicQuality::Balanced:
    default:
        return "balanced";
    }
}

void parseRawDecodeArgument(
    const Arguments& args,
    std::size_t& index,
    photonstack::RawDecodeOptions& options
) {
    const auto& arg = args[index];
    const Option option(args, index);
    if (arg == "--raw-white-balance") {
        const auto value = option.value("camera, auto, daylight, or manual");
        if (value == "camera") {
            options.whiteBalanceMode = photonstack::RawWhiteBalanceMode::Camera;
        } else if (value == "auto") {
            options.whiteBalanceMode = photonstack::RawWhiteBalanceMode::Auto;
        } else if (value == "daylight") {
            options.whiteBalanceMode = photonstack::RawWhiteBalanceMode::Daylight;
        } else if (value == "manual") {
            options.whiteBalanceMode = photonstack::RawWhiteBalanceMode::Manual;
        } else {
            throw CommandError{"ArgumentInvalid", "--raw-white-balance must be camera, auto, daylight, or manual"};
        }
        return;
    }
    if (arg == "--raw-exposure-bias") {
        options.exposureBias = option.number("a stop value", "a number");
        if (options.exposureBias < -5.0F || options.exposureBias > 5.0F) {
            throw CommandError{"ArgumentInvalid", "--raw-exposure-bias must be between -5 and 5 stops"};
        }
        return;
    }
    if (arg == "--raw-temperature") {
        options.manualWhiteBalanceTemperature = option.number("a Kelvin value", "a number");
        if (options.manualWhiteBalanceTemperature < 2000.0F ||
            options.manualWhiteBalanceTemperature > 50000.0F) {
            throw CommandError{"ArgumentInvalid", "--raw-temperature must be between 2000 and 50000 Kelvin"};
        }
        return;
    }
    if (arg == "--raw-tint") {
        options.manualWhiteBalanceTint = option.number("a value", "a number");
        if (options.manualWhiteBalanceTint < -150.0F || options.manualWhiteBalanceTint > 150.0F) {
            throw CommandError{"ArgumentInvalid", "--raw-tint must be between -150 and 150"};
        }
        return;
    }
    if (arg == "--raw-black-value") {
        options.manualBlackLevel = option.number("a normalized value", "a number");
        if (options.manualBlackLevel < 0.0F || options.manualBlackLevel > 1.0F) {
            throw CommandError{"ArgumentInvalid", "--raw-black-value must be between 0 and 1"};
        }
        return;
    }
    if (arg == "--raw-black-level") {
        const auto value = option.value("camera, auto, or manual");
        if (value == "camera") {
            options.blackLevelMode = photonstack::RawBlackLevelMode::Camera;
        } else if (value == "auto") {
            options.blackLevelMode = photonstack::RawBlackLevelMode::Auto;
        } else if (value == "manual") {
            options.blackLevelMode = photonstack::RawBlackLevelMode::Manual;
        } else {
            throw CommandError{"ArgumentInvalid", "--raw-black-level must be camera, auto, or manual"};
        }
        return;
    }
    if (arg == "--raw-demosaic") {
        const auto value = option.value("fast or high");
        if (value == "fast") {
            options.demosaicQuality = photonstack::RawDemosaicQuality::Fast;
        } else if (value == "balanced") {
            options.demosaicQuality = photonstack::RawDemosaicQuality::Balanced;
        } else if (value == "high") {
            options.demosaicQuality = photonstack::RawDemosaicQuality::High;
        } else {
            throw CommandError{"ArgumentInvalid", "--raw-demosaic must be fast or high (balanced is a legacy alias)"};
        }
        return;
    }
    if (arg == "--raw-linear") {
        options.linearOutput = option.onOff();
        return;
    }
    throw CommandError{"ArgumentInvalid", "Unknown RAW decode option: " + arg};
}

static bool isSupportedImagePath(const std::filesystem::path& path) {
    auto extension = path.extension().string();
    std::transform(extension.begin(), extension.end(), extension.begin(),
                   [](unsigned char c) { return static_cast<char>(std::tolower(c)); });
    return extension == ".png" || extension == ".jpg" || extension == ".jpeg" || extension == ".heic" ||
           extension == ".heif" || extension == ".hif" || extension == ".tif" || extension == ".tiff" ||
           photonstack::isFitsPath(path) || photonstack::isRawPath(path);
}

std::vector<std::filesystem::path> collectDirectoryInputs(const std::filesystem::path& directory) {
    std::vector<std::filesystem::path> inputs;
    for (const auto& entry : std::filesystem::directory_iterator(directory)) {
        if (entry.is_regular_file() && isSupportedImagePath(entry.path())) {
            inputs.push_back(entry.path());
        }
    }
    std::sort(inputs.begin(), inputs.end());
    return inputs;
}

FitsDemosaic fitsDemosaic(std::string_view value) {
    if (value == "bilinear") return FitsDemosaic::Bilinear;
    if (value == "malvar") return FitsDemosaic::Malvar;
    if (value == "menon") return FitsDemosaic::Menon;
    if (value == "ratio") return FitsDemosaic::Ratio;
    if (value == "malvar-guarded") return FitsDemosaic::MalvarGuarded;
    throw CommandError{"ArgumentInvalid", "--fits-demosaic requires bilinear, malvar, menon, ratio or malvar-guarded"};
}

std::filesystem::path BatchOutputPaths::next(const std::filesystem::path& source) {
    const auto stem = source.stem();
    const auto base = prefix_ + (stem.empty() ? "frame" : stem.string());
    auto candidate = directory_ / (base + extension_);
    const auto [entry, inserted] = nextSuffix_.try_emplace(candidate.string(), 2);
    // A real file named "light-2" can occupy a numbered slot before the
    // second "light" arrives. Also reserve generated names for later inputs.
    if (!inserted) {
        auto& suffix = entry->second;
        do {
            candidate = directory_ / (base + "-" + std::to_string(suffix++) + extension_);
        } while (!nextSuffix_.try_emplace(candidate.string(), 2).second);
    }
    if (std::filesystem::symlink_status(candidate).type() == std::filesystem::file_type::not_found)
        return candidate;

    // Only a reused directory needs an identity index. Following links here
    // also catches aliases through a symlinked parent and hard-linked frames.
    if (!originals_) {
        originals_.emplace();
        const auto remember = [&](const std::filesystem::path& path) {
            if (const auto file = regularFileVersion(path))
                originals_->emplace(file->device, file->inode);
            else if (std::filesystem::exists(path))
                throw CommandError{"InputPathInvalid", "Cannot verify batch input: " + platform::utf8Path(path)};
        };
        if (reference_) remember(*reference_);
        for (const auto& path : frames_) remember(path);
    }
    const auto file = regularFileVersion(candidate);
    if (!file) throw CommandError{"OutputPathInvalid", "Cannot verify batch output: " + platform::utf8Path(candidate)};
    if (originals_->contains({file->device, file->inode}))
        throw CommandError{"OutputConflictsWithInput", "Batch output would overwrite an input: " + platform::utf8Path(candidate)};
    return candidate;
}

void writeWithProgress(const ImageBuffer& image, const std::filesystem::path& path,
                       const std::string& task, const std::string& command, bool reportWholeImageRows) {
    const ImageCodec codec;
    printProgressEvent(task, command, "write", 0.91);
    if (image.channels == 4) {
        const auto result = codec.writeRows(image, path, [&](const ImageRowConsumer& consumer) {
            const auto rowSamples = static_cast<std::size_t>(image.width) * image.channels;
            const auto interval = std::max<std::uint32_t>(1, image.height / 100);
            for (std::uint32_t row = 0; row < image.height; ++row) {
                if (!consumer(row, image.pixels.data() + row * rowSamples, rowSamples)) return false;
                const auto completed = row + 1;
                if (completed == image.height || completed % interval == 0) {
                    const double fraction = static_cast<double>(completed) / image.height;
                    printProgressEvent(task, command, "write", 0.91 + fraction * 0.08, completed, image.height);
                }
            }
            return true;
        });
        if (result.ok) return;
        if (result.errorCode != "ImageRowWriteUnsupported") checkResult(result);
    }
    checkResult(codec.write(image, path));
    if (reportWholeImageRows) printProgressEvent(task, command, "write", 0.99, image.height, image.height);
    else printProgressEvent(task, command, "write", 0.99);
}

} // namespace photonstack::cli
