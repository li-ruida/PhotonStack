#include "ImageCommands.hpp"
#include "CommandOutput.hpp"
#include "LayerImage.hpp"
#include "ManifestLine.hpp"
#include "OutputPath.hpp"
#include "photonstack/FileDigest.hpp"
#include "photonstack/ImageCodec.hpp"
#include "photonstack/ImageInspector.hpp"
#include "photonstack/MaskBrush.hpp"
#include "photonstack/Platform/PathEncoding.hpp"

#include <fstream>
#include <iostream>
#include <set>
#include <sstream>

namespace photonstack::cli {
namespace {

using Path = std::filesystem::path;
struct Request {
    Path input, strokes, output;
    std::string base;
    std::uint32_t width = 0, height = 0;
};

Request parse(const Arguments& args) {
    Request request;
    std::set<std::string> seen;
    for (std::size_t i = 0; i < args.size(); ++i) {
        const auto& flag = args[i];
        if (!seen.insert(flag).second) throw CommandError{"ArgumentInvalid", "Repeated option: " + flag};
        Option option(args, i);
        auto path = [&] {
            const auto& value = option.value();
            if (value.empty() || value.starts_with("--")) throw CommandError{"ArgumentMissing", flag + " needs a path"};
            return platform::nativePath(value);
        };
        if (flag == "--input") request.input = path();
        else if (flag == "--output") request.output = path();
        else if (flag == "--strokes") request.strokes = path();
        else if (flag == "--width") request.width = option.integer();
        else if (flag == "--height") request.height = option.integer();
        else if (flag == "--base") request.base = option.value();
        else throw CommandError{"ArgumentInvalid", "Unknown mask-brush option: " + flag};
    }
    if (layerImageExtension(request.output) != ".png")
        throw CommandError{"ArgumentInvalid", "Specify --output <new.png>"};
    if (!request.input.empty()) {
        if (seen.contains("--base") || seen.contains("--width") || seen.contains("--height") || request.strokes.empty())
            throw CommandError{"ArgumentInvalid", "Use --input with --strokes and without blank mask options"};
    } else {
        if (request.base != "black" && request.base != "white")
            throw CommandError{"ArgumentInvalid", "Specify --input or --base black|white --width W --height H"};
        validateMaskBrushSize(request.width, request.height);
    }
    return request;
}

double fraction(std::istringstream& line) {
    std::string word;
    if ((line >> word) && word.find_first_not_of("0123456789+-.eE") == std::string::npos) {
        try {
            std::size_t length = 0;
            const auto value = std::stod(word, &length);
            if (length == word.size() && value >= 0 && value <= 1) return value;
        } catch (const std::logic_error&) {}
    }
    throw std::invalid_argument("Expected a decimal mask brush value in [0, 1]");
}

std::vector<MaskBrushStroke> readStrokes(const Path& path, std::size_t& points) {
    std::ifstream stream(path, std::ios::binary);
    std::string text;
    if (!readManifestLine(stream, text) || text != "PHOTONSTACK_MASK_BRUSH 1")
        throw std::invalid_argument("Expected PHOTONSTACK_MASK_BRUSH 1");
    std::vector<MaskBrushStroke> strokes;
    while (readManifestLine(stream, text)) {
        if (strokes.size() >= maxMaskBrushStrokes) throw std::invalid_argument("Too many mask strokes");
        std::istringstream line(std::move(text));
        std::string mode;
        line >> mode;
        auto& stroke = strokes.emplace_back();
        if (mode == "hide") stroke.mode = MaskBrushMode::Hide;
        else if (mode == "reveal") stroke.mode = MaskBrushMode::Reveal;
        else throw std::invalid_argument("Expected hide or reveal at the start of the stroke");
        stroke.diameterFraction = fraction(line);
        if (stroke.diameterFraction < .0001) throw std::invalid_argument("Minimum diameter fraction is 0.0001");
        stroke.opacity = fraction(line);
        do {
            if (++points > maxMaskBrushPoints) throw std::invalid_argument("Too many mask brush points");
            stroke.points.push_back({fraction(line), fraction(line)});
        } while (line >> std::ws && !line.eof());
    }
    if (!stream.eof() || stream.bad() || strokes.empty()) throw std::invalid_argument("Missing or unreadable mask strokes");
    return strokes;
}

ImageBuffer baseMask(const Request& request) {
    if (!request.input.empty()) {
        const auto info = ImageInspector{}.inspect(request.input);
        checkResult(info);
        const auto& m = info.metadata;
        validateMaskBrushSize(m.width, m.height);
        if (m.orientation > 1 || m.format == ImageFormat::RAW)
            throw std::invalid_argument("Use an upright raster mask or a FITS weight map");
        auto mask = readLayerImage(request.input, true);
        if (mask.width != m.width || mask.height != m.height)
            throw std::invalid_argument("Decoded mask dimensions differ from header");
        return mask;
    }
    ImageBuffer mask;
    mask.width = request.width;
    mask.height = request.height;
    mask.colorEncoding = ColorEncoding::SRGB;
    mask.pixels.resize(mask.sampleCount(), request.base == "white" ? 1.F : 0.F);
    return mask;
}

} // namespace

int paintMask(const Arguments& args) {
    try {
        const auto request = parse(args);
        NewOutputFile publication(request.output);
        std::optional<FileVersion> inputVersion, strokeVersion;
        if (!request.input.empty() && !(inputVersion = regularFileVersion(request.input)))
            throw CommandError{"InputMissing", "Cannot verify input mask"};
        std::size_t points = 0;
        std::vector<MaskBrushStroke> strokes;
        if (!request.strokes.empty()) {
            strokeVersion = regularFileVersion(request.strokes);
            if (!strokeVersion || strokeVersion->size > 64 * 1024 * 1024)
                throw std::invalid_argument("Expected a regular mask stroke file of at most 64 MiB");
            strokes = readStrokes(request.strokes, points);
        }
        printProgressEvent("mask-brush", "mask-brush", "paint", .1);
        auto result = renderMaskBrushStrokes(baseMask(request), strokes);
        printProgressEvent("mask-brush", "mask-brush", "write", .9);
        ImageWriteOptions options;
        options.bitDepth = ImageWriteBitDepth::Eight;
        options.straightPNG = true;
        checkResult(ImageCodec{}.write(result, publication.file(), options));
        if ((inputVersion && regularFileVersion(request.input) != inputVersion) ||
            (strokeVersion && regularFileVersion(request.strokes) != strokeVersion))
            throw CommandError{"InputChanged", "Mask or strokes changed while drawing"};
        publication.publish();
        std::cout << R"({"type":"complete","command":"mask-brush","output":")"
                  << jsonEscape(platform::utf8Path(request.output)) << R"(","width":)" << result.width
                  << R"(,"height":)" << result.height << R"(,"bitsPerChannel":8,"strokes":)" << strokes.size()
                  << R"(,"points":)" << points << "}\n";
        return 0;
    } catch (const std::invalid_argument& e) {
        throw CommandError{"MaskBrushInvalid", e.what()};
    }
}

} // namespace photonstack::cli
