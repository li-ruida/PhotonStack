#pragma once

#include <optional>
#include <string>

namespace photonstack::cli {

std::string jsonEscape(const std::string& value);
void printError(const std::string& code, const std::string& message);
void printProgressEvent(
    const std::string& task,
    const std::string& command,
    const std::string& stage,
    double progress,
    std::optional<std::size_t> step = std::nullopt,
    std::optional<std::size_t> total = std::nullopt
);

} // namespace photonstack::cli
