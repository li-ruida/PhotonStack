#pragma once

#include "CommandArguments.hpp"
#include "photonstack/Curves.hpp"
#include "photonstack/ImageCodec.hpp"
#include <filesystem>
#include <optional>
#include <unordered_map>
#include <string_view>

namespace photonstack::cli {

void parseRawDecodeArgument(
    const Arguments& args,
    std::size_t& index,
    photonstack::RawDecodeOptions& options
);
std::string rawWhiteBalanceName(photonstack::RawWhiteBalanceMode mode);
std::string rawBlackLevelName(photonstack::RawBlackLevelMode mode);
std::string rawDemosaicName(photonstack::RawDemosaicQuality quality);

ImageReadOptions scientificFitsReadOptions();
FitsDemosaic fitsDemosaic(std::string_view value);
bool parseCfaGains(const Arguments& args, std::size_t& index, std::array<float, 3>& gains);
std::optional<CurvesOptions> parseCurvePoints(const std::string& value);
std::optional<CurveChannel> parseCurveChannel(const std::string& value);
std::string curveChannelName(CurveChannel channel);
std::vector<std::filesystem::path> collectDirectoryInputs(const std::filesystem::path& directory);

// Assign the same names, in input order, for registration and cleanup.
// File creation and existing-file checks remain with the image writer.
class BatchOutputPaths {
  public:
    BatchOutputPaths(const std::filesystem::path& directory, const std::string& prefix, const std::string& extension)
        : directory_(directory), prefix_(prefix), extension_(extension) {}

    std::filesystem::path next(const std::filesystem::path& source);

  private:
    std::filesystem::path directory_;
    std::string prefix_, extension_;
    std::unordered_map<std::string, std::size_t> nextSuffix_;
};

void writeWithProgress(const ImageBuffer& image, const std::filesystem::path& path,
                       const std::string& task, const std::string& command,
                       bool reportWholeImageRows = true);

} // namespace photonstack::cli
