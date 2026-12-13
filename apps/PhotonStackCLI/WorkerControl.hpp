#pragma once
#include <cstdlib>
#include <string_view>
#if defined(__unix__) || defined(__APPLE__)
#include <cerrno>
#include <poll.h>
#include <unistd.h>
#endif

namespace photonstack::runtime {
// The desktop worker receives a dedicated input socket. A normal CLI invocation
// never reads stdin. Only the workflow coordinator waits, between publications.
// In-flight kernels and file writes can finish before their resources are freed.
class WorkerControl {
#if defined(__unix__) || defined(__APPLE__)
    bool connected_ = false;
    bool paused_ = false;
public:
    WorkerControl() {
        const auto* mode = std::getenv("PHOTONSTACK_WORKER_CONTROL");
        connected_ = mode && std::string_view(mode) == "stdin-v1";
    }
    void checkpoint() {
        while (connected_) {
            pollfd input{STDIN_FILENO, POLLIN, 0};
            const auto ready = ::poll(&input, 1, paused_ ? -1 : 0);
            if (!ready) return;
            if (ready < 0 && errno == EINTR) continue;
            if (ready < 0 || !(input.revents & POLLIN)) break;
            char commands[64];
            const auto count = ::read(input.fd, commands, sizeof commands);
            if (count < 0 && errno == EINTR) continue;
            if (count <= 0) break;
            for (ssize_t i = 0; i < count; ++i) {
                if (commands[i] == 'P') paused_ = true;
                if (commands[i] == 'R') paused_ = false;
            }
        }
        // Losing the controller cannot leave an orphan waiting indefinitely.
        connected_ = false;
    }
#else
public:
    void checkpoint() {}
#endif
};
} // namespace photonstack::runtime
