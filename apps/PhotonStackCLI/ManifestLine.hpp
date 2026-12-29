#pragma once

#include <istream>
#include <stdexcept>
#include <string>

namespace photonstack::cli {

// Read binary streams so the Windows CRT cannot fold a second CR. Only a
// consumed LF pairs with a CR. Keep an unterminated final record intact.
inline bool readManifestLine(std::istream& input, std::string& line) {
    if (!std::getline(input, line)) return false;
    if (!input.eof() && !line.empty() && line.back() == '\r') line.pop_back();
    if (line.find_first_of("\r\0", 0, 2) != std::string::npos)
        throw std::invalid_argument("Unexpected carriage return or NUL in manifest");
    return true;
}

} // namespace photonstack::cli
