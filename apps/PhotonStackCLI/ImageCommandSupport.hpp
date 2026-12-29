#pragma once

#include "CommandArguments.hpp"
#include "photonstack/Curves.hpp"
#include "photonstack/ImageCodec.hpp"
#include <filesystem>
#include <initializer_list>
#include <optional>
#include <set>
#include <span>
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

// For commands that permit replacing an unrelated output. Commands with
// create-only publication continue to use NewOutputFile or NewProductDirectory.
void requireDistinctOutput(const std::filesystem::path& output,
                           std::initializer_list<std::optional<std::filesystem::path>> sources,
                           std::span<const std::filesystem::path> frames = {});

// Registration and cleanup reserve names in input order, before any writes.
// Borrow the frame list for the duration of planning.
class BatchOutputPaths {
  public:
    BatchOutputPaths(const std::filesystem::path& directory, const std::string& prefix, const std::string& extension,
                     std::span<const std::filesystem::path> frames, std::optional<std::filesystem::path> reference = {})
        : directory_(directory), prefix_(prefix), extension_(extension), frames_(frames), reference_(reference) {}

    std::filesystem::path next(const std::filesystem::path& source);

  private:
    std::filesystem::path directory_;
    std::string prefix_, extension_;
    std::span<const std::filesystem::path> frames_;
    std::optional<std::filesystem::path> reference_;
    std::optional<std::set<std::pair<std::uint64_t, std::uint64_t>>> originals_;
    std::unordered_map<std::string, std::size_t> nextSuffix_;
};

void writeWithProgress(const ImageBuffer& image, const std::filesystem::path& path,
                       const std::string& task, const std::string& command,
                       bool reportWholeImageRows = true);

} // namespace photonstack::cli
