#include "ImageCommands.hpp"
#include "LayerImage.hpp"
#include "CommandOutput.hpp"
#include "OutputPath.hpp"
#include "photonstack/FileDigest.hpp"
#include "photonstack/FitsCodec.hpp"
#include "photonstack/LayerCompositor.hpp"
#include "photonstack/Platform/PathEncoding.hpp"
#include <algorithm>
#include <cctype>
#include <iostream>
#include <map>
#include <set>

namespace photonstack::cli {
namespace {

using Path = std::filesystem::path;
struct Input {
    Path image, mask;
    LayerStyle style;
    bool digestMask = false;
};

LayerBlend mode(const std::string& name) {
    if (name == "normal") return LayerBlend::Normal;
    if (name == "lighten") return LayerBlend::Lighten;
    if (name == "screen") return LayerBlend::Screen;
    if (name == "multiply") return LayerBlend::Multiply;
    if (name == "overlay") return LayerBlend::Overlay;
    throw CommandError{"ArgumentInvalid", "Unknown blend mode: " + name};
}

double fraction(const Option& option, double maximum = 1) {
    const auto& token = option.value();
    std::size_t used = 0;
    try {
        const auto number = std::stod(token, &used);
        if (used == token.size() && number >= 0 && number <= maximum) return number;
    } catch (const std::logic_error&) {}
    throw CommandError{"ArgumentInvalid", "Layer parameter outside the allowed range: " + token};
}

std::vector<Input> parse(const Arguments& args, Path& output) {
    std::vector<Input> layers;
    std::set<std::string> seen;
    auto finishLayer = [&] {
        if (!layers.empty() && layers.back().mask.empty() &&
            (seen.contains("--invert") || seen.contains("--density") || seen.contains("--feather") || seen.contains("--mask-digest")))
            throw CommandError{"ArgumentInvalid", "Mask adjustments require --mask on the same layer"};
        seen.clear();
    };
    for (std::size_t i = 0; i < args.size(); ++i) {
        const auto& flag = args[i];
        Option option(args, i);
        auto path = [&] {
            const auto& text = option.image();
            if (text.empty() || text.starts_with("--")) throw CommandError{"ArgumentMissing", flag + " needs a path"};
            return platform::nativePath(text);
        };
        if (flag == "--output" && output.empty()) {
            output = path();
        } else if (flag == "--layer") {
            finishLayer();
            layers.emplace_back().image = path();
        } else {
            if (layers.empty() || !seen.insert(flag).second)
                throw CommandError{"ArgumentInvalid", "Missing --layer or repeated option: " + flag};
            auto& input = layers.back();
            if (flag == "--mask") input.mask = path();
            else if (flag == "--mask-digest") input.digestMask = true;
            else if (flag == "--blend") input.style.blend = mode(option.value());
            else if (flag == "--opacity") input.style.opacity = fraction(option);
            else if (flag == "--invert") input.style.invert = option.onOff();
            else if (flag == "--density") input.style.density = fraction(option);
            else if (flag == "--feather") input.style.feather = fraction(option, .1);
            else throw CommandError{"ArgumentInvalid", "Invalid layer option: " + flag};
        }
    }
    finishLayer();
    if (layers.empty() || (layerImageExtension(output) != ".fits" && layerImageExtension(output) != ".png"))
        throw CommandError{"ArgumentMissing", "Expected --output <new.png|new.fits> and at least one --layer <image>"};
    return layers;
}

} // namespace

std::string layerImageExtension(const Path& path) {
    auto text = platform::utf8Path(path.extension());
    std::transform(text.begin(), text.end(), text.begin(), [](unsigned char c) { return std::tolower(c); });
    return text;
}

ImageBuffer readLayerImage(const Path& path, bool mask) {
    const bool fits = isFitsPath(path);
    ImageReadOptions options;
    options.straightPNG = true;
    if (fits) {
        const auto cards = readFitsPrimaryValues(path);
        const auto color = cards.find("PSCOLOR");
        if (cards.contains("NAXIS3") && std::stoll(cards.at("NAXIS3")) == 2)
            throw CommandError{"ImageEncodingInvalid", "Select mono, RGB or RGBA FITS for a layer"};
        if (cards.contains("BAYERPAT") || (color != cards.end() && color->second != "Linear" &&
            color->second != "LINEAR-SRGB" && color->second != "SRGB-DISPLAY"))
            throw CommandError{"ImageEncodingInvalid", "Develop CFA or unknown FITS encodings before compositing"};
        // Layer images use the native display normalization. A mask is a
        // weight map: never stretch it to the min/max of this frame.
        options.fits.maskNonFinitePixels = !mask;
        if (mask) options.fits.mode = FitsDecodeMode::Scientific;
    } else {
        static const std::set<std::string> types{".png", ".jpg", ".jpeg", ".tif", ".tiff", ".heic", ".heif", ".hif"};
        if (!types.contains(layerImageExtension(path)))
            throw CommandError{"ImageFormatUnsupported", "Select a developed raster image or FITS master"};
    }
    auto decoded = ImageCodec{}.read(path, options);
    checkResult(decoded);
    // The native renderer works on display code values with color
    // management disabled. This does not turn a composite into a master.
    if (fits) decoded.image.colorEncoding = ColorEncoding::SRGB;
    return std::move(decoded.image);
}

int composeLayers(const Arguments& args) {
    Path output;
    const auto inputs = parse(args, output);
    NewOutputFile publication(output);
    std::map<Path, FileVersion> versions;
    for (const auto& input : inputs) {
        for (const auto* path : {&input.image, &input.mask}) {
            if (path->empty() || versions.contains(*path)) continue;
            const auto version = regularFileVersion(*path);
            if (!version) throw CommandError{"InputMissing", "Cannot verify layer input: " + platform::utf8Path(*path)};
            versions.emplace(*path, *version);
        }
    }
    LayerCompositor stack;
    std::vector<std::string> maskDigests;
    for (std::size_t i = 0; i < inputs.size(); ++i) {
        printProgressEvent("layer-compose", "layer-compose", "composite", .9 * i / inputs.size(), i + 1, inputs.size());
        const auto& input = inputs[i];
        const auto mask = input.mask.empty() ? ImageBuffer{} : readLayerImage(input.mask, true);
        // Bind a generated mask to the precise decoded samples used here.
        // Container metadata and PNG compression differ by platform.
        if (input.digestMask) {
            const auto* bytes = reinterpret_cast<const unsigned char*>(mask.pixels.data());
            maskDigests.push_back(std::to_string(mask.width) + "x" + std::to_string(mask.height) + ":" +
                                  bytesSHA256({bytes, mask.pixels.size() * sizeof(float)}));
        }
        try {
            stack.add(readLayerImage(input.image, false), input.style, mask.empty() ? nullptr : &mask);
        } catch (const std::invalid_argument& e) {
            throw CommandError{"LayerInvalid", e.what()};
        }
    }
    auto result = std::move(stack).finish();
    printProgressEvent("layer-compose", "layer-compose", "write", .9);
    const bool fits = isFitsPath(output);
    if (fits) {
        checkResult(FitsCodec{}.write(result, publication.file(), nullptr, nullptr, FitsOutputDomain::DisplaySRGB));
    } else {
        ImageWriteOptions options;
        options.bitDepth = ImageWriteBitDepth::Sixteen;
        options.straightPNG = true;
        checkResult(ImageCodec{}.write(result, publication.file(), options));
    }
    for (const auto& [path, version] : versions)
        if (regularFileVersion(path) != version)
            throw CommandError{"InputChanged", "Layer changed while compositing: " + platform::utf8Path(path)};
    publication.publish();
    std::cout << R"({"type":"complete","command":"layer-compose","domain":"display","output":")"
              << jsonEscape(platform::utf8Path(output)) << R"(","layers":)" << inputs.size()
              << R"(,"width":)" << result.width << R"(,"height":)" << result.height
              << R"(,"bitsPerChannel":)" << (fits ? 32 : 16);
    if (!maskDigests.empty()) {
        std::cout << R"(,"maskDigests":[)";
        for (std::size_t i = 0; i < maskDigests.size(); ++i)
            std::cout << (i ? "," : "") << '"' << maskDigests[i] << '"';
        std::cout << ']';
    }
    std::cout << "}\n";
    return 0;
}

} // namespace photonstack::cli
