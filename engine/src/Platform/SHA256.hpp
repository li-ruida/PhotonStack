#pragma once
#include <algorithm>
#include <array>
#include <cstdint>
#include <memory>
#include <span>
#include <stdexcept>
#ifdef __APPLE__
#define COMMON_DIGEST_FOR_OPENSSL
#include <CommonCrypto/CommonDigest.h>
#elif defined(_WIN32)
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#include <bcrypt.h>
#else
#include <openssl/evp.h>
#endif

namespace photonstack::platform {
class SHA256 {
#ifdef __APPLE__
    CC_SHA256_CTX ctx;
#elif defined(_WIN32)
    BCRYPT_ALG_HANDLE provider = nullptr;
    BCRYPT_HASH_HANDLE hash = nullptr;
#else
    std::unique_ptr<EVP_MD_CTX, decltype(&EVP_MD_CTX_free)> ctx{EVP_MD_CTX_new(), EVP_MD_CTX_free};
#endif
  public:
    SHA256() {
#ifdef __APPLE__
        if (!CC_SHA256_Init(&ctx)) throw std::runtime_error("Cannot initialize SHA-256");
#elif defined(_WIN32)
        if (BCryptOpenAlgorithmProvider(&provider, BCRYPT_SHA256_ALGORITHM, nullptr, 0) < 0)
            throw std::runtime_error("Cannot initialize SHA-256");
        if (BCryptCreateHash(provider, &hash, nullptr, 0, nullptr, 0, 0) < 0) {
            BCryptCloseAlgorithmProvider(provider, 0);
            throw std::runtime_error("Cannot create SHA-256 state");
        }
#else
        if (!ctx || EVP_DigestInit_ex(ctx.get(), EVP_sha256(), nullptr) != 1) throw std::runtime_error("Cannot initialize SHA-256");
#endif
    }
    SHA256(const SHA256&) = delete;
    SHA256& operator=(const SHA256&) = delete;
    ~SHA256() {
#ifdef _WIN32
        BCryptDestroyHash(hash);
        BCryptCloseAlgorithmProvider(provider, 0);
#endif
    }
    void update(std::span<const unsigned char> bytes) {
#if defined(__APPLE__) || defined(_WIN32)
        while (!bytes.empty()) {
            const auto n = std::min<std::size_t>(bytes.size(), UINT32_MAX);
#ifdef _WIN32
            if (BCryptHashData(hash, const_cast<PUCHAR>(bytes.data()), static_cast<ULONG>(n), 0) < 0)
#else
            if (!CC_SHA256_Update(&ctx, bytes.data(), static_cast<CC_LONG>(n)))
#endif
                throw std::runtime_error("Cannot update SHA-256");
            bytes = bytes.subspan(n);
        }
#else
        if (EVP_DigestUpdate(ctx.get(), bytes.data(), bytes.size()) != 1) throw std::runtime_error("Cannot update SHA-256");
#endif
    }
    std::array<unsigned char, 32> finish() {
        std::array<unsigned char, 32> digest{};
#ifdef __APPLE__
        if (!CC_SHA256_Final(digest.data(), &ctx)) throw std::runtime_error("Cannot finalize SHA-256");
#elif defined(_WIN32)
        if (BCryptFinishHash(hash, digest.data(), static_cast<ULONG>(digest.size()), 0) < 0)
            throw std::runtime_error("Cannot finalize SHA-256");
#else
        unsigned size = 0;
        if (EVP_DigestFinal_ex(ctx.get(), digest.data(), &size) != 1 || size != digest.size())
            throw std::runtime_error("Cannot finalize SHA-256");
#endif
        return digest;
    }
};
} // namespace photonstack::platform
