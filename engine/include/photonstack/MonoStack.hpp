#pragma once

#include "photonstack/FitsCodec.hpp"

namespace photonstack {
// Only an explicitly declared sensor-domain monochrome sequence can produce
// a scientific mono plane. Identical RGB values or a one-plane CFA are not proof.
struct MonoStackIdentity {
    std::string filter, object, units;
    bool operator==(const MonoStackIdentity&) const = default;
};

inline std::optional<MonoStackIdentity> calibratedMonoIdentity(const std::filesystem::path& path) {
    if (!isFitsPath(path)) return std::nullopt;
    try {
        const auto h = readFitsPrimaryValues(path);
        if (h.at("PSLAYOUT") != "MONO" || h.at("PSCALIB") != "sensor-v1" ||
            h.at("PSBIAS") != "removed" || h.at("PSCOLOR") != "Linear" ||
            h.contains("BAYERPAT") || h.at("BITPIX") != "-32" ||
            !(h.at("NAXIS") == "2" || (h.at("NAXIS") == "3" && h.at("NAXIS3") == "1")))
            return std::nullopt;
        MonoStackIdentity identity{h.at("FILTER"), h.at("OBJECT"), h.at("BUNIT")};
        if (!identity.filter.empty() && !identity.object.empty() && !identity.units.empty()) return identity;
    } catch (const std::invalid_argument&) {
        // Missing or ambiguous optional metadata disables only this extra product.
    } catch (const std::out_of_range&) {}
    return std::nullopt;
}

// The original four-channel stack is left unchanged. Zero coverage is encoded
// as NaN in the channel plane. The companion map keeps fractional coverage.
bool writeMonoStack(const ImageBuffer& stack, const MonoStackIdentity& identity,
                    const std::optional<SolvedPanel>& referenceSky, std::size_t count,
                    const std::filesystem::path& science, const std::filesystem::path& coverage);
} // namespace photonstack
