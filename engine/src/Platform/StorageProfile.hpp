#pragma once
#include "photonstack/Storage/AccessPlan.hpp"
#include <cstdlib>
#include <filesystem>
#include <string_view>
#ifdef __APPLE__
#include <sys/mount.h>
#elif defined(__linux__)
#include <linux/magic.h>
#include <sys/vfs.h>
#elif defined(_WIN32)
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#endif

namespace photonstack::platform {

// Avoid interleaving hundreds of source reads on removable, remote or
// unknown volumes. An explicit SSD hint is also useful for local scratch.
inline bool supportsWindowedReads(const std::filesystem::path& directory) {
    if (const char* hint = std::getenv("PHOTONSTACK_SOURCE_STORAGE"))
        return std::string_view(hint) == "ssd";
#if defined(__APPLE__) && defined(__aarch64__)
    struct statfs info{}, data{};
    return ::statfs(directory.c_str(), &info) == 0 && (info.f_flags & MNT_LOCAL) &&
        ::statfs("/System/Volumes/Data", &data) == 0 &&
        info.f_fsid.val[0] == data.f_fsid.val[0] && info.f_fsid.val[1] == data.f_fsid.val[1];
#else
    (void)directory;
    return false;
#endif
}

inline bool networkVolume(const std::filesystem::path& directory) {
#ifdef __APPLE__
    struct statfs info{};
    return ::statfs(directory.c_str(), &info) == 0 && !(info.f_flags & MNT_LOCAL);
#elif defined(__linux__)
    struct statfs info{};
    if (::statfs(directory.c_str(), &info) != 0) return false;
    if (info.f_type == NFS_SUPER_MAGIC) return true;
#ifdef SMB_SUPER_MAGIC
    if (info.f_type == SMB_SUPER_MAGIC) return true;
#endif
#ifdef CIFS_SUPER_MAGIC
    if (info.f_type == CIFS_SUPER_MAGIC) return true;
#endif
#ifdef SMB2_SUPER_MAGIC
    if (info.f_type == SMB2_SUPER_MAGIC) return true;
#endif
    return false;
#elif defined(_WIN32)
    // root_path() can stop after the server on UNC paths. GetDriveTypeW
    // expects a share root or a mapped drive, so handle UNC explicitly.
    const std::wstring_view path(directory.native());
    if (path.starts_with(L"\\\\?\\UNC\\") ||
        (path.starts_with(L"\\\\") && !path.starts_with(L"\\\\?\\") && !path.starts_with(L"\\\\.\\"))) return true;
    const auto root = directory.root_path();
    return !root.empty() && GetDriveTypeW(root.c_str()) == DRIVE_REMOTE;
#else
    (void)directory;
    return false;
#endif
}

inline storage::AccessPlan storageProfile(const std::filesystem::path& directory, const char* variable) {
    using namespace storage;
    if (const char* value = std::getenv(variable)) {
        const std::string_view hint(value);
        if (hint == "hdd") return AccessPlan::forMedium(Medium::Rotating);
        if (hint == "network") return AccessPlan::forMedium(Medium::Network);
        if (hint == "ssd" || hint == "local") return AccessPlan::forMedium(Medium::Local);
    }
    return AccessPlan::forMedium(networkVolume(directory) ? Medium::Network : Medium::Local);
}
} // namespace photonstack::platform
