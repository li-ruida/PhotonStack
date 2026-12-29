#include "CommandOutput.hpp"
#include <algorithm>
#include <cstdlib>
#include <iostream>
#include <string_view>

namespace photonstack::cli {

std::string jsonEscape(const std::string& value) {
    std::string escaped;
    escaped.reserve(value.size());
    for (const char c : value) {
        switch (c) {
        case '\\':
            escaped += "\\\\";
            break;
        case '"':
            escaped += "\\\"";
            break;
        case '\n':
            escaped += "\\n";
            break;
        case '\r':
            escaped += "\\r";
            break;
        case '\t':
            escaped += "\\t";
            break;
        default:
            if (static_cast<unsigned char>(c) < 0x20) {
                constexpr char hex[] = "0123456789abcdef";
                escaped += "\\u00";
                escaped += hex[(static_cast<unsigned char>(c) >> 4) & 15];
                escaped += hex[static_cast<unsigned char>(c) & 15];
            } else {
                escaped += c;
            }
            break;
        }
    }
    return escaped;
}

static bool progressEventsEnabled() {
    const char* value = std::getenv("PHOTONSTACK_PROGRESS");
    return value != nullptr && std::string_view(value) == "1";
}

void printProgressEvent(
    const std::string& task,
    const std::string& command,
    const std::string& stage,
    double progress,
    std::optional<std::size_t> step,
    std::optional<std::size_t> total
) {
    if (!progressEventsEnabled()) {
        return;
    }

    const double clampedProgress = std::clamp(progress, 0.0, 1.0);
    std::cout << "{\"type\":\"progress\",\"task\":\"" << jsonEscape(task)
              << "\",\"command\":\"" << jsonEscape(command)
              << "\",\"stage\":\"" << jsonEscape(stage)
              << "\",\"progress\":" << clampedProgress;
    if (step.has_value()) {
        std::cout << ",\"step\":" << step.value();
    }
    if (total.has_value()) {
        std::cout << ",\"total\":" << total.value();
    }
    std::cout << "}\n";
    std::cout.flush();
}

void printError(const std::string& code, const std::string& message) {
    std::cerr << "{\n"
              << "  \"type\": \"error\",\n"
              << "  \"code\": \"" << jsonEscape(code) << "\",\n"
              << "  \"message\": \"" << jsonEscape(message) << "\"\n"
              << "}\n";
}

} // namespace photonstack::cli
