#pragma once
#include <string_view>

namespace photonstack::runtime {

// Only the workflow coordinator calls checkpoint(), between publications.
// A normal CLI invocation never reads stdin.
class WorkerControl {
  public:
#if defined(_WIN32) || defined(__unix__) || defined(__APPLE__)
    static constexpr std::string_view protocol = "stdin-v1";
#else
    static constexpr std::string_view protocol{};
#endif

    WorkerControl();
    void checkpoint();

  private:
    bool connected_ = false;
    bool paused_ = false;
};

} // namespace photonstack::runtime
