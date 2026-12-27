#include "photonstack/FileDigest.hpp"
#include "Platform/SourceFile.hpp"
#include "Platform/SHA256.hpp"

namespace photonstack {
namespace {
std::string hexDigest(const std::array<unsigned char, 32>& digest) {
    std::string text;
    text.reserve(64);
    constexpr char hex[] = "0123456789abcdef";
    for (const auto v : digest) { text += hex[v >> 4]; text += hex[v & 15]; }
    return text;
}
} // namespace

std::optional<FileVersion> regularFileVersion(const std::filesystem::path& path) {
    return platform::SourceFile::named(path, true);
}

struct DigestingFileReader::Impl {
    std::filesystem::path path;
    bool follow;
    platform::SHA256 hash;
    platform::SourceFile file;
    FileVersion before;
    std::uint64_t hashed = 0;
    std::string digest;
    Impl(const std::filesystem::path& path, bool follow) : path(path), follow(follow), file(path, follow) {
        const auto version = file.version();
        if (!version) throw std::runtime_error("Cannot open regular source for SHA-256: " + platform::utf8Path(path));
        before = *version;
    }

    void readExact(std::uint64_t offset, std::span<unsigned char> bytes) const {
        if (!file.readExact(offset, bytes))
            throw std::runtime_error("Cannot read source for SHA-256: " + platform::utf8Path(path));
    }
    void hashThrough(std::uint64_t end) {
        if (hashed >= end) return;
        const auto capacity = std::min<std::uint64_t>(end - hashed, 4U << 20);
        auto buffer = std::make_unique_for_overwrite<unsigned char[]>(capacity);
        while (hashed < end) {
            std::span bytes(buffer.get(), static_cast<std::size_t>(std::min(capacity, end - hashed)));
            readExact(hashed, bytes);
            hash.update(bytes);
            hashed += bytes.size();
        }
    }
};

DigestingFileReader::DigestingFileReader(const std::filesystem::path& path, bool followSymlinks)
    : impl_(std::make_unique<Impl>(path, followSymlinks)) {}
DigestingFileReader::~DigestingFileReader() = default;
std::uint64_t DigestingFileReader::size() const { return impl_->before.size; }
void DigestingFileReader::readAt(std::uint64_t offset, std::span<unsigned char> bytes) {
    auto& reader = *impl_;
    if (offset > size() || bytes.size() > size() - offset) throw std::runtime_error("File read exceeds source size");
    reader.hashThrough(offset);
    reader.readExact(offset, bytes);
    if (const auto end = offset + bytes.size(); end > reader.hashed) {
        reader.hash.update(bytes.subspan(static_cast<std::size_t>(reader.hashed - offset)));
        reader.hashed = end;
    }
}
std::string DigestingFileReader::finish() {
    auto& reader = *impl_;
    reader.hashThrough(size());
    if (reader.before != reader.file.version() || reader.before != platform::SourceFile::named(reader.path, reader.follow))
        throw std::runtime_error("Source changed during SHA-256: " + platform::utf8Path(reader.path));
    if (reader.digest.empty()) reader.digest = hexDigest(reader.hash.finish());
    return reader.digest;
}

std::string fileSHA256(const std::filesystem::path& path) { return DigestingFileReader(path, true).finish(); }
FileDigestSnapshot digestRegularFile(const std::filesystem::path& path, std::size_t prefixBytes) {
    DigestingFileReader reader(path);
    FileDigestSnapshot out;
    out.size = reader.size();
    out.prefix.resize(std::min<std::uint64_t>(out.size, prefixBytes));
    reader.readAt(0, {reinterpret_cast<unsigned char*>(out.prefix.data()), out.prefix.size()});
    out.sha = reader.finish();
    return out;
}
std::string bytesSHA256(std::span<const unsigned char> bytes) {
    platform::SHA256 hash;
    hash.update(bytes);
    return hexDigest(hash.finish());
}
} // namespace photonstack
