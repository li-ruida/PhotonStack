#pragma once

#include <charconv>
#include <cmath>
#include <cstdint>
#include <stdexcept>
#include <string>
#include <type_traits>
#include <vector>

namespace photonstack::cli {

using Arguments = std::vector<std::string>;

// Keep command diagnostics distinct from exceptions raised by the engine.
// The command boundary serializes a failure once, including workflow steps.
struct CommandError {
    std::string code;
    std::string message;
};

template <typename Result>
void checkResult(const Result& result) {
    if (!result.ok) throw CommandError{result.errorCode, result.message};
}

inline float parseFiniteFloat(const std::string& text) {
    std::size_t parsed = 0;
    const float value = std::stof(text, &parsed);
    if (parsed != text.size() || !std::isfinite(value)) {
        throw std::invalid_argument("Expected a finite floating-point value");
    }
    return value;
}

template <typename T>
T parseUnsignedInteger(const std::string& text) {
    static_assert(std::is_unsigned_v<T>);
    T value = 0;
    const auto* begin = text.data();
    const auto* end = begin + text.size();
    const auto [parsedEnd, error] = std::from_chars(begin, end, value);
    if (error == std::errc::result_out_of_range) {
        throw std::out_of_range("Unsigned integer is out of range");
    }
    if (text.empty() || error != std::errc{} || parsedEnd != end) {
        throw std::invalid_argument("Expected an unsigned integer");
    }
    return value;
}

// A view of one option in a left-to-right scan. Only consume the following
// token when the handler asks for it. Flags and positional files need no value.
class Option {
  public:
    Option(const Arguments& args, std::size_t& index)
        : args_(args), index_(index), name_(args[index]) {}

    const std::string& value(const char* expected = "a value") const {
        if (index_ + 1 >= args_.size()) throw CommandError{"ArgumentMissing", name_ + " requires " + expected};
        return args_[++index_];
    }

    const std::string& image() const { return value("an image path"); }

    // Range checks belong to the command. Some commands accept zero or a
    // negative sentinel even when the usage describes the normal range.
    float number(const char* expected = "a number", const char* invalid = nullptr) const {
        const auto& token = value(expected);
        try {
            return parseFiniteFloat(token);
        } catch (const std::exception&) {
            throw CommandError{"ArgumentInvalid", name_ + " must be " + (invalid ? invalid : expected)};
        }
    }

    template <typename T = std::uint32_t>
    T integer(const char* expected = "a positive integer") const {
        const auto& token = value(expected);
        try {
            return parseUnsignedInteger<T>(token);
        } catch (const std::exception&) {
            throw CommandError{"ArgumentInvalid", name_ + " must be " + expected};
        }
    }

    bool onOff() const {
        const auto& token = value("on or off");
        if (token == "on" || token == "true" || token == "1") return true;
        if (token == "off" || token == "false" || token == "0") return false;
        throw CommandError{"ArgumentInvalid", name_ + " must be on or off"};
    }

  private:
    const Arguments& args_;
    std::size_t& index_;
    const std::string& name_;
};

} // namespace photonstack::cli
