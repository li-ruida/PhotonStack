#include "WorkerControl.hpp"
#include <cstdlib>
#if defined(_WIN32)
#include <windows.h>
#elif defined(__unix__) || defined(__APPLE__)
#include <cerrno>
#include <poll.h>
#include <unistd.h>
#endif

namespace photonstack::runtime {

WorkerControl::WorkerControl() {
    const auto* mode = std::getenv("PHOTONSTACK_WORKER_CONTROL");
    connected_ = !protocol.empty() && mode && protocol == mode;
#if defined(_WIN32)
    // The desktop host supplies a synchronous byte pipe. A console or
    // redirected file is never a control channel.
    if (connected_) connected_ = GetFileType(GetStdHandle(STD_INPUT_HANDLE)) == FILE_TYPE_PIPE;
#endif
}

void WorkerControl::checkpoint() {
    while (connected_) {
        char commands[64];
#if defined(_WIN32)
        const auto input = GetStdHandle(STD_INPUT_HANDLE);
        if (!paused_) {
            DWORD available = 0;
            if (!PeekNamedPipe(input, nullptr, 0, nullptr, &available, nullptr)) break;
            if (!available) return;
        }
        // Only this coordinator reads the pipe. While paused a blocking read
        // wakes on resume or when the controller closes its end of the pipe.
        DWORD count = 0;
        if (!ReadFile(input, commands, sizeof commands, &count, nullptr) || !count) break;
#elif defined(__unix__) || defined(__APPLE__)
        pollfd input{STDIN_FILENO, POLLIN, 0};
        const auto ready = ::poll(&input, 1, paused_ ? -1 : 0);
        if (!ready) return;
        if (ready < 0 && errno == EINTR) continue;
        if (ready < 0 || !(input.revents & POLLIN)) break;
        const auto count = ::read(input.fd, commands, sizeof commands);
        if (count < 0 && errno == EINTR) continue;
        if (count <= 0) break;
#else
        constexpr unsigned count = 0;
        break;
#endif
        for (const auto command : std::string_view(commands, static_cast<std::size_t>(count))) {
            if (command == 'P') paused_ = true;
            if (command == 'R') paused_ = false;
        }
    }
    // Losing the controller cannot leave an orphan waiting indefinitely.
    connected_ = false;
}

} // namespace photonstack::runtime
