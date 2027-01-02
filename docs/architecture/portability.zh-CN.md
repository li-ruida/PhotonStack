# 跨平台构建、验证和发布

## 构建边界

| 层 | 入口 | 需要证明的行为 |
|---|---|---|
| 可移植子集 | `PHOTONSTACK_PORTABLE_ONLY=ON` | MSVC 和 Linux 原生编译器能编译核心类型、运行时、调度和工作流，无 Apple SDK 或图像 SDK |
| CPU 工作进程 | `cmake --preset worker` | C++ 引擎、C 桥和 CLI 一起链接，使用平台解码器、压缩库和摘要服务。Windows 用 UCRT64，Linux 用系统库 |
| macOS 应用 | `cmake --preset debug` 与 `tools/scripts/test-swift.sh` | 系统框架、SwiftPM 的引擎源码集合、工作区和 CLI 集成 |
| 交付包 | `tools/scripts/package-windows.py` | 从同一套 UCRT 递归解析 x64 DLL，核对包归属和摘要，解压后从独立目录运行桌面和工作进程 |
| 图像核对 | `python3 tests/portable/parity.py <工作进程路径>` | 七组独立测试分别输出合法的 SHA-256。任何一项失败、遗漏或格式错误均终止，全部完成后输出一行可直接比较的 JSON |

测试层使用真正的命令行和文件。macOS 与 Windows 比较堆栈、配准与显影、单图编辑、拼接、图层合成、蒙版笔刷及星点蒙版。FITS 测试比较文件，TIFF 测试按固定字节序比较解码后的全部 16 位分量，容器布局与 ICC 元数据单独处理。七组通过仅覆盖给定夹具，不能推导 Apple RAW 与 LibRaw 对任意相机文件都相同。

## 调研与取舍

* [libjxl v0.11.1 的构建矩阵](https://github.com/libjxl/libjxl/blob/v0.11.1/.github/workflows/build_test.yml)把编译器、系统依赖及测试入口分开处理。这里保留两个构建层，避免只有基础库通过就放行带图像编解码器的工作进程。跨平台核对统一调用同一脚本，消除 PowerShell 连续运行多条原生命令时早期失败被后续退出码覆盖的路径。
* [MSYS2 的 CI 指南](https://www.msys2.org/docs/ci/)和 [setup-msys2 的环境参数](https://github.com/msys2/setup-msys2/blob/44f5200f40cc9c28b5d3fdc83540783f92d61f5e/action.yml)明确区分 UCRT64、MINGW64 和 MSYS。沿用托管 Windows 镜像的 MSYS2，显式指定 UCRT64 和测试解释器。按[上游更新流程](https://www.msys2.org/docs/updating/)在临时 runner 里更新后重启 shell，再安装、记录依赖版本。项目测试和 Python/Tk 冻结共用 runner 自带的 64 位 CPython 3.12。[实机记录](https://github.com/li-ruida/PhotonStack/actions/runs/53292831658)暴露了 MSYS2 Python 3.14 的路径表示与交付环境不一致。独立 XISF 测试仍加载 UCRT64 的编解码库。避免把编译器目录加到交付包的运行 PATH。
* [checkout v6 的参数](https://github.com/actions/checkout/blob/d23441a48e516b6c34aea4fa41551a30e30af803/action.yml)允许关闭凭据持久化。[首次整合运行](https://github.com/li-ruida/PhotonStack/actions/runs/53292726331)显示仓库允许列表按完整引用匹配，固定提交与版本标签即使解析到同一份代码也无法互换。CI 沿用允许的 `actions/checkout@v6`，只读仓库，无需发布权限。构建日志中保留依赖包版本。滚动镜像和 MSYS2 仓库仍会变化。
* [PyInstaller 6.22.3 可复现构建说明](https://github.com/pyinstaller/pyinstaller/blob/v6.22.3/doc/advanced-topics.rst#creating-a-reproducible-build)及 [SOURCE_DATE_EPOCH 规范](https://reproducible-builds.org/docs/source-date-epoch/)覆盖启动器时间戳和 Python 哈希随机化。设置此变量时仅对冻结进程固定哈希种子，ZIP 使用排序后的路径及 UTC 时间，最早为 1980 年。CMake 的 `string(TIMESTAMP)` 也读取此变量。重做完整二进制仍需同一源码、工具链、依赖、环境与编译选项，签名和公证另行核验。

## 失败基线及修复依据

[运行 52787561779](https://github.com/li-ruida/PhotonStack/actions/runs/52787561779) 对应提交 [5cc4ce7](https://github.com/li-ruida/PhotonStack/commit/5cc4ce7d7486782648fbce79f6280bbf2ee15706)。两个可移植子集任务通过，完整构建分别遇到三种故障，最终的跨端比较因此未执行。

| 任务 | 证据 | 修复及验证 |
|---|---|---|
| [Ubuntu 26.04，GCC 15.2](https://github.com/li-ruida/PhotonStack/actions/runs/52787561779/job/163392085086) | XISF 中 `std::all_of`、`std::reverse` 未声明 | 直接包含 `<algorithm>`。全量构建及独立 XISF 夹具覆盖该文件 |
| [Windows，GCC 16.2.0-9](https://github.com/li-ruida/PhotonStack/actions/runs/52787561779/job/163392085071) | 链接器报告 `rangeWorkerLimit` 的 TLS 初始化函数重复定义 | 头文件保留 `extern thread_local`，在各构建都编入的 `WorkerPool.cpp` 定义一次。覆盖跨翻译单元传递、线程隔离、嵌套与异常恢复 |
| [macOS 26 ARM64，AppleClang 21](https://github.com/li-ruida/PhotonStack/actions/runs/52787561779/job/163392084570) | RAW 测试记录 18 次解码缓存命中、16 帧分带、0 帧区域缓存，原日志缺少实际预算 | 测试分别记录分析和配准阶段的实际预算。额外运行比阈值少 1 字节的场景，严格检查区域开关、普通分带、重读、释放与图像结果 |

`PHOTONSTACK_OPTIONAL_MEMORY_BYTES` 仅给出上限。系统按物理内存的三分之一、估算可用内存的一半和请求值取最小值，内存压力可能在两个阶段之间变化。分析阶段保留空间后至少有 2 GiB 才为本夹具捕获区域用星表，配准阶段须再次满足 2 GiB。此测试的 18 张 DNG 在 1538×1546 下，每张 RGBA 浮点图约 36.28 MiB，保留了 32 MiB 准入边界。缩小到该边界以下将失去高预算分支。未修改生产调度策略，也未强制系统预留内存。

## 复现步骤

从已合入目标分支的确定提交创建干净目录，记录完整提交及测试前的工作树状态。先在对应原生 runner 上复现。

```sh
git rev-parse HEAD
git status --porcelain
export SOURCE_DATE_EPOCH="$(git log -1 --format=%ct)"
cmake --preset worker
cmake --build --preset worker --parallel 4
ctest --preset worker
```

Windows 在 UCRT64 shell 中先执行 `export PHOTONSTACK_TEST_CODEC_DIR="$(cygpath -m /ucrt64/bin)"`，并在配置命令中传入 `-DPython3_EXECUTABLE="C:/实际路径/Python312/python.exe"`。在带 Tk 的 Windows x64 Python 环境中安装与 CI 相同版本的 PyInstaller，运行 `python tools/scripts/package-windows.py --ucrt64 C:/msys64/ucrt64`。将生成的 ZIP 解压到带空格和中文的路径，再运行 `python tests/portable/parity.py "<解压目录>/PhotonStack/photonstack.exe"`。macOS 用 debug 预设全量构建、运行 CTest，并指定 `PHOTONSTACK_TEST_CLI` 运行 Swift 集成测试。将 macOS 的 parity 输出与 Windows 解压包输出完整比较，任一键缺失均失败。

### macOS 上的 Windows 交叉回归

额外的离线复验可用相同提交和预先验证的 x64 工具链。示例假设 `TOOLCHAIN` 指向配置 x86_64-windows-gnu、依赖头文件、库、归档器和资源编译器的 CMake 文件，`UCRT64` 旁保留同一批依赖的 `var/lib/pacman/local` 清单。编译、缓存、Wine 前缀、HOME 和临时目录均使用本轮独立路径。不得共享正在运行的 Wine 前缀或覆盖已发布的 ZIP。

```sh
cmake -S . -B build/win64 -DCMAKE_TOOLCHAIN_FILE="$TOOLCHAIN" \
  -DCMAKE_BUILD_TYPE=Release -DCMAKE_CXX_FLAGS_RELEASE="-O2 -DNDEBUG" \
  -DPHOTONSTACK_ENABLE_IPO=OFF -DPHOTONSTACK_BUILD_TESTS=ON
cmake --build build/win64 --parallel 4 --target photonstack \
  photonstack_worker_pool_tests photonstack_imaging_tests photonstack_raster_tests \
  photonstack_execution_plan_tests photonstack_preview_tests
python3 tools/scripts/package-windows.py --source-desktop \
  --worker build/win64/apps/PhotonStackCLI/photonstack.exe \
  --ucrt64 "$UCRT64" --out-dir build/win64
```

将 ZIP 展开到隔离的 C 盘，另复制本提交的 `tests` 和 `apps/PhotonStackDesktop` 供回归脚本导入。仅在隔离前缀中用 Windows Python 运行七组核对，测试进程使用系统 PATH。冻结测试需复制 `tools/scripts/package-windows.py`、许可证、版本、第三方声明和 OpenNGC 资源，并把相同依赖置于该前缀的 MSYS2 目录。运行上述 Windows 打包命令，指定实际交叉构建的 `--worker`。核对解压包的版本、动态库清单、桌面 `--smoke-test` 及正常启动和关闭。Wine 可发现 PE 装载和跨端像素问题，原生 Windows、签名、SmartScreen 与实际 GPU 仍须分别验证。

## 本地结果与边界

2027-01-02 在平台分支独立工作树验证。以下数字来自各项修复的分支验证，整合后的验收另行记录。

* macOS ARM64 的 Debug 完整清单通过 138/138，重新配置后单跑新增编辑核对、线程池、SwiftPM 与 CMake 边界、XISF 四项均通过。独立 Release 可移植子集通过 6/6。旧工作进程实测上限 1 GiB、2 GiB 减 1 字节时，均有 16 个分带帧、0 个区域缓存帧。2 GiB 时实测 16 个区域缓存帧，重放读取 17 帧，释放 85,823,346 字节。额外以 1 GiB 限制整个 RAW 脚本也通过。旧 Actions 日志未保留当时的预算，无法回推具体值。
* 在 Wine 11 隔离前缀中使用 MSYS2 GCC 16.2.0-8 编译同一组线程池源文件。旧定义重现 TLS 重复链接错误，单一定义编译、链接和运行均成功。该工具链与 runner 相差一个打包修订版。
* x64 工作进程用 Clang 19.1.7 与 UCRT64 库交叉构建。Wine 内 CPython 3.12.11、PyInstaller 6.22.3 冻结后，解压包通过 27 份测试脚本与启动检查。另测工作台实际窗口可见、能响应、正常退出。七组摘要与 macOS Debug 一致，六个 Windows C++ 测试程序均通过。此处没有原生 Windows runner 的执行结果。
* 同一工作进程、同一批 DLL 和桌面源码，设置相同的 `SOURCE_DATE_EPOCH`，在 UTC、Asia/Shanghai 分别生成的源码桌面 ZIP 逐字节一致。添加额外 DLL 和篡改一个 DLL 的负例都被拒绝。尚未验证两个独立编译、独立签名的安装器逐字节相同。
* Linux ARM64 全量构建完成。在内核 6.12.44 的临时虚拟机里，4 ms 时钟粒度暴露同一 inode、同大小、同时间戳但内容不同的预览与桌面源文件缓存问题。加入同期的预览和源文件版本修复后，原 30 个 worker 检查加线程池和运行时共 32/32 通过。额外重复 18 次配准和 18 次图层输入替换均通过。这里使用 Linux ARM64 和 Clang，仍需在托管 Ubuntu x86-64 上验证 GCC。
* 使用 [actionlint 1.7.9](https://github.com/rhysd/actionlint/releases/tag/v1.7.9) 校验工作流。对错误的测试退出码、缺失摘要、错误键和多行注入分别做了拒绝测试。原生 runner 仍负责验证实际镜像、MSYS2 更新、托管 Python 和系统签名环境。
