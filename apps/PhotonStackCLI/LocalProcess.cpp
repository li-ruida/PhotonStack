#include "LocalProcess.hpp"
#include "JobPlatform.hpp"
#include <chrono>
#include <stdexcept>
#include <thread>
#ifdef _WIN32
#include <memory>
#include <type_traits>
#elif defined(__APPLE__) || defined(__linux__)
#include <cerrno>
#include <cstring>
#include <csignal>
#include <fcntl.h>
#include <spawn.h>
#include <sys/wait.h>
#include <unistd.h>
extern char** environ;
#endif

namespace {
volatile std::sig_atomic_t interrupted = 0;
void interrupt(int value) { interrupted = value; }

#ifdef _WIN32
// CreateProcessW takes one command line. Escape both internal quotes and the
// run of backslashes immediately before the closing quote for the C runtime.
void appendArgument(std::wstring& line, const std::string& arg) {
    line += L" \"";
    std::size_t slashes = 0;
    for (const auto c : photonstack::platform::nativePath(arg).wstring()) {
        if (c == L'\\') {
            ++slashes;
            continue;
        }
        line.append(c == L'"' ? 2 * slashes + 1 : slashes, L'\\');
        line += c;
        slashes = 0;
    }
    line.append(2 * slashes, L'\\');
    line += L'"';
}
#endif
} // namespace

void runLocalProcess(const std::filesystem::path& executable, const std::vector<std::string>& args,
                     const std::filesystem::path& directory, unsigned timeoutSeconds,
                     const std::string& logName, const std::string& label) {
    if (!executable.is_absolute() || !std::filesystem::is_regular_file(executable) ||
        timeoutSeconds < 1 || timeoutSeconds > 600)
        throw std::invalid_argument("Select an executable local tool and a 1...600 second timeout");
    if (logName.empty() || logName.find_first_of("/\\:") != std::string::npos)
        throw std::invalid_argument("Invalid local process log name");
    photonstack::cli::JobSignals signals(interrupted, interrupt);
    const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(timeoutSeconds);
    const auto check = [&]() -> std::string {
        if (interrupted) return label + " cancelled";
        if (std::chrono::steady_clock::now() >= deadline) return label + " timed out";
        std::error_code ec;
        const auto size = std::filesystem::file_size(directory / logName, ec);
        return !ec && size > 16 * 1024 * 1024 ? label + " log exceeded limit" : "";
    };
#ifdef _WIN32
    const auto volume = GetDriveTypeW(executable.root_path().c_str());
    if (_wcsicmp(executable.extension().c_str(), L".exe") || volume == DRIVE_REMOTE)
        throw std::invalid_argument("Select a local Windows executable (.exe)");
    auto line = L"\"" + executable.wstring() + L"\"";
    for (const auto& arg : args) appendArgument(line, arg);
    const auto fail = [&] {
        throw std::system_error(static_cast<int>(GetLastError()), std::system_category(), label + " cannot start");
    };
    using Handle = std::unique_ptr<void, decltype(&CloseHandle)>;
    Handle job(CreateJobObjectW(nullptr, nullptr), CloseHandle);
    JOBOBJECT_EXTENDED_LIMIT_INFORMATION limits{};
    limits.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
    if (!job || !SetInformationJobObject(job.get(), JobObjectExtendedLimitInformation, &limits, sizeof limits)) fail();

    SECURITY_ATTRIBUTES inherit{sizeof(SECURITY_ATTRIBUTES), nullptr, TRUE};
    Handle input(CreateFileW(L"NUL", GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE, &inherit,
                             OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, nullptr), CloseHandle);
    if (input.get() == INVALID_HANDLE_VALUE) {
        input.release();
        fail();
    }
    Handle log(CreateFileW((directory / logName).c_str(), GENERIC_WRITE, FILE_SHARE_READ, &inherit,
                           CREATE_NEW, FILE_ATTRIBUTE_NORMAL, nullptr), CloseHandle);
    if (log.get() == INVALID_HANDLE_VALUE) {
        log.release();
        fail();
    }

    // Assign the job atomically and restrict inheritance to the two streams.
    // Even an abrupt worker exit closes the last job handle and stops helpers.
    SIZE_T bytes = 0;
    InitializeProcThreadAttributeList(nullptr, 2, 0, &bytes);
    std::vector<unsigned char> storage(bytes);
    auto* attributes = reinterpret_cast<LPPROC_THREAD_ATTRIBUTE_LIST>(storage.data());
    if (!InitializeProcThreadAttributeList(attributes, 2, 0, &bytes)) fail();
    std::unique_ptr<std::remove_pointer_t<LPPROC_THREAD_ATTRIBUTE_LIST>, decltype(&DeleteProcThreadAttributeList)>
        cleanup(attributes, DeleteProcThreadAttributeList);
    HANDLE group = job.get(), streams[] = {input.get(), log.get()};
    if (!UpdateProcThreadAttribute(attributes, 0, PROC_THREAD_ATTRIBUTE_JOB_LIST, &group, sizeof group, nullptr, nullptr) ||
        !UpdateProcThreadAttribute(attributes, 0, PROC_THREAD_ATTRIBUTE_HANDLE_LIST, streams, sizeof streams, nullptr, nullptr)) fail();
    STARTUPINFOEXW info{};
    info.StartupInfo.cb = sizeof info;
    info.StartupInfo.dwFlags = STARTF_USESTDHANDLES;
    info.StartupInfo.hStdInput = input.get();
    info.StartupInfo.hStdOutput = info.StartupInfo.hStdError = log.get();
    info.lpAttributeList = attributes;
    PROCESS_INFORMATION pi{};
    if (!CreateProcessW(executable.c_str(), line.data(), nullptr, nullptr, TRUE,
                        CREATE_NO_WINDOW | EXTENDED_STARTUPINFO_PRESENT, nullptr, directory.c_str(),
                        &info.StartupInfo, &pi)) fail();
    CloseHandle(pi.hThread);
    Handle child(pi.hProcess, CloseHandle);
    std::string failure;
    DWORD state;
    do {
        state = WaitForSingleObject(child.get(), 20);
        failure = check();
    } while (state == WAIT_TIMEOUT && failure.empty());
    // A successful wrapper must not leave helpers modifying results.
    JOBOBJECT_BASIC_ACCOUNTING_INFORMATION accounting{};
    for (int attempt = 0;; ++attempt) {
        if (!QueryInformationJobObject(job.get(), JobObjectBasicAccountingInformation, &accounting,
                                       sizeof accounting, nullptr))
            throw std::runtime_error(label + " cannot check child processes");
        if (!accounting.ActiveProcesses) break;
        if ((!attempt && !TerminateJobObject(job.get(), 1)) || attempt == 250)
            throw std::runtime_error(label + " cannot stop child processes");
        std::this_thread::sleep_for(std::chrono::milliseconds(20));
    }
    if (!failure.empty()) throw std::runtime_error(failure);
    DWORD status = 0;
    if (state != WAIT_OBJECT_0 || !GetExitCodeProcess(child.get(), &status) || status)
        throw std::runtime_error(label + " failed; diagnostic log is on stderr");
#elif defined(__APPLE__) || defined(__linux__)
    if (access(executable.c_str(), X_OK)) throw std::invalid_argument("Select an executable local tool");
    std::vector<std::string> storage{executable.string()};storage.insert(storage.end(),args.begin(),args.end());
    std::vector<char*> argv;for(auto& s:storage)argv.push_back(s.data());argv.push_back(nullptr);
    posix_spawn_file_actions_t actions;posix_spawnattr_t attributes;
    posix_spawn_file_actions_init(&actions);posix_spawnattr_init(&attributes);
#if defined(__APPLE__) && __ENVIRONMENT_MAC_OS_X_VERSION_MIN_REQUIRED__ >= 260000
    int error = posix_spawn_file_actions_addchdir(&actions, directory.c_str());
#else
    int error = posix_spawn_file_actions_addchdir_np(&actions, directory.c_str());
#endif
    if(!error)error=posix_spawn_file_actions_addopen(&actions,STDIN_FILENO,"/dev/null",O_RDONLY,0);
    if(!error)error=posix_spawn_file_actions_addopen(&actions,STDOUT_FILENO,logName.c_str(),O_WRONLY|O_CREAT|O_EXCL,0600);
    if(!error)error=posix_spawn_file_actions_adddup2(&actions,STDOUT_FILENO,STDERR_FILENO);
    sigset_t mask,defaults;sigemptyset(&mask);sigemptyset(&defaults);sigaddset(&defaults,SIGINT);sigaddset(&defaults,SIGTERM);
    if(!error)error=posix_spawnattr_setsigmask(&attributes,&mask);
    if(!error)error=posix_spawnattr_setsigdefault(&attributes,&defaults);
    if(!error)error=posix_spawnattr_setpgroup(&attributes,0);
    if(!error)error=posix_spawnattr_setflags(&attributes,POSIX_SPAWN_SETPGROUP|POSIX_SPAWN_SETSIGMASK|POSIX_SPAWN_SETSIGDEF);
    pid_t pid=-1;
    if(!error)error=posix_spawn(&pid,executable.c_str(),&actions,&attributes,argv.data(),environ);
    posix_spawn_file_actions_destroy(&actions);posix_spawnattr_destroy(&attributes);
    if(error)throw std::runtime_error(label+" cannot start: "+std::string(std::strerror(error)));
    std::string failure;int status=0;
    for(;;){
        const auto state=waitpid(pid,&status,WNOHANG);
        if(state==pid)break;
        if(state<0&&errno!=EINTR){failure=label+" wait failed";break;}
        failure = check();
        if(!failure.empty())break;
        std::this_thread::sleep_for(std::chrono::milliseconds(20));
    }
    // Also prevent a successful wrapper from leaving a helper behind.
    kill(-pid,SIGTERM);
    if(!failure.empty()){
        std::this_thread::sleep_for(std::chrono::milliseconds(150));kill(-pid,SIGKILL);
        while(waitpid(pid,&status,0)<0&&errno==EINTR){}
        throw std::runtime_error(failure);
    }
    kill(-pid,SIGKILL);
    if(!WIFEXITED(status)||WEXITSTATUS(status)!=0)throw std::runtime_error(label+" failed; diagnostic log is on stderr");
#else
    throw std::runtime_error("External tools are unsupported on this platform");
#endif
}
