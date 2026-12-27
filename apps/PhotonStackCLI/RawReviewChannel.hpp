#pragma once
#include "photonstack/DeepSkyWorkflow.hpp"
#ifdef __APPLE__
#include <cstdlib>
#include <cstring>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <unistd.h>

namespace photonstack::cli {
// The bundled app sends exactly one descriptor before the first checkpoint.
// Raw CLI invocations and older launchers never touch standard input here.
class RawReviewChannel final : public RawReviewMemory {
    int fd_ = -1;
    std::span<unsigned char> mapping_;
public:
    RawReviewChannel() = default;
    RawReviewChannel(const RawReviewChannel&) = delete;
    RawReviewChannel& operator=(const RawReviewChannel&) = delete;
    ~RawReviewChannel() override { release(); }

    bool receive() {
        const auto* control = std::getenv("PHOTONSTACK_WORKER_CONTROL");
        const auto* version = std::getenv("PHOTONSTACK_RAW_REVIEW");
        if (!control || std::strcmp(control, "stdin-v1") || !version || std::strcmp(version, "memory-v1")) return false;
        char tag{};
        iovec data{&tag, 1};
        alignas(cmsghdr) char ancillary[CMSG_SPACE(sizeof(int))]{};
        msghdr msg{};
        msg.msg_iov = &data;
        msg.msg_iovlen = 1;
        msg.msg_control = ancillary;
        msg.msg_controllen = sizeof ancillary;
        if (recvmsg(STDIN_FILENO, &msg, MSG_DONTWAIT) != 1) return false;
        const auto* header = CMSG_FIRSTHDR(&msg);
        if (!header || header->cmsg_level != SOL_SOCKET || header->cmsg_type != SCM_RIGHTS ||
            header->cmsg_len != CMSG_LEN(sizeof(int))) return false;
        std::memcpy(&fd_, CMSG_DATA(header), sizeof fd_);
        return tag == 'M' && !(msg.msg_flags & MSG_CTRUNC);
    }
    std::span<unsigned char> map(std::size_t limit, bool writing) override {
        struct stat info{};
        // Only an anonymous Darwin shared-memory object. Never truncate or
        // map a regular file, even one with no remaining directory entry.
        if (fd_ < 0 || !limit || !mapping_.empty() || fstat(fd_, &info) ||
            (info.st_mode & S_IFMT) || info.st_nlink || info.st_uid != getuid()) return {};
        if (writing) {
            if (info.st_size || ftruncate(fd_, off_t(limit))) return {};
        } else {
            if (info.st_size <= 0 || std::uint64_t(info.st_size) > limit) return {};
            limit = std::size_t(info.st_size);
        }
        auto* address = mmap(nullptr, limit, writing ? PROT_READ | PROT_WRITE : PROT_READ, MAP_SHARED, fd_, 0);
        if (address == MAP_FAILED) return {};
        mapping_ = {static_cast<unsigned char*>(address), limit};
        return mapping_;
    }
    void release() override {
        if (!mapping_.empty()) munmap(mapping_.data(), mapping_.size());
        mapping_ = {};
        if (fd_ >= 0) close(fd_);
        fd_ = -1;
    }
};
} // namespace photonstack::cli
#endif
