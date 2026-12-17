#pragma once

#include "OutputPath.hpp"
#include "photonstack/FileDigest.hpp"
#include "photonstack/FitsCodec.hpp"
#include "photonstack/IntegerExportRange.hpp"
#include "photonstack/ScientificFitsExport.hpp"
#include <iomanip>
#include <sstream>

namespace photonstack::cli {

inline std::string rangeJSON(const IntegerExportRange& range) {
    const auto counts = [](const auto& values) {
        return "[" + std::to_string(values[0]) + "," + std::to_string(values[1]) + "," +
            std::to_string(values[2]) + "]";
    };
    std::ostringstream out;
    out << std::boolalpha << std::setprecision(15)
        << "{\"total\":" << range.total << ",\"covered\":" << range.covered << ",\"partial\":" << range.partial
        << ",\"coverageFraction\":" << double(range.covered) / range.total
        << ",\"clipped\":" << range.clipped
        << ",\"clippedFraction\":" << (range.covered ? double(range.clipped) / range.covered : 0)
        << ",\"below\":" << counts(range.below) << ",\"above\":" << counts(range.above)
        << ",\"visible\":" << range.visible << ",\"nearBlack\":" << range.nearBlack
        << ",\"nearWhite\":" << range.nearWhite
        << ",\"needsConfirmation\":" << range.needsConfirmation() << "}";
    return out.str();
}

inline std::string copyOriginalFits(const std::filesystem::path& input, const std::filesystem::path& output) {
    NewOutputFile publication(output);
    const auto version = regularFileVersion(input);
    const auto info = FitsCodec().inspect(input);
    if (!version || !info.ok) throw std::invalid_argument("Select a FITS image to copy");
    const auto sha = fileSHA256(input);
    std::filesystem::copy_file(input, publication.file());
    if (version != regularFileVersion(input) || fileSHA256(publication.file()) != sha)
        throw std::runtime_error("The original FITS changed while copying");
    publication.publish();
    return sha;
}

} // namespace photonstack::cli
