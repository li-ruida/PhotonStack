# 跨平台验收记录与重跑说明

[方案入口](README.zh-CN.md) · [精度与降噪](engine.zh-CN.md) · [预览边界](preview.zh-CN.md) · [共享桌面](desktop.zh-CN.md) · [构建与复验](portability.zh-CN.md)

## 结论和取样

2027 年 1 月 2 日在 Apple M5 Pro 上，以干净提交 `5cc4ce7` 为原版。各开发工作树从明确的提交派生，集成到 `main`。计时针对同一份输入、配方和构建配置。没有将开发目录中的其他改动、私有素材、应用设置、缓存或生成的图片放进 Git。下面将性能采样的版本和后续修复分开记录，便于复核。

| 记号 | 对应提交 | 用途 |
|---|---|---|
| 原版 | `5cc4ce7` | 性能、图像和旧工程语义基线 |
| 首轮 | `40ca009` | 预览、降噪、线程池、桌面和跨端脚本首次汇合 |
| 复测 | `f131097` | 含等亮星排序和静默解算修复。随后 `fe91b99` 调整 Windows CI 的解释器及测试依赖 |
| 收尾 | 本文所在的主线 | 检查归档、延迟预览、极端申请及解算失败等边界，再跑端到端验证 |

两份 Release CLI 均关闭 IPO。原版二进制 SHA-256 为 `58dd66413c8a059c0ea52c2175fcde4b4528bd38c33a995222b480df655aa5b8`，复测为 `9737bd6fbf989d7ecb74efd6383bf53ea94220a200b06a2b80a46a7502173d56`。不同机器、工具链或链接路径可能产生不同文件摘要。下载和编译后先记录自己的摘要。

## 小图预览

固定 6048 × 4032、4 平面、BITPIX = −32 的线性 FITS。每种尺寸六对，轮换先后顺序。单次耗时包括启动、整张扫描、缩放、PNG 编码以及系统 time 外壳。表格取中位数。内存是单个 CLI 的峰值驻留集，每 MiB 为 1,048,576 字节。

| 宽度 | 原版 ms | 复测 ms | 加速比 | 原版 MiB | 复测 MiB |
|---:|---:|---:|---:|---:|---:|
| 200 | 236.05 | 104.94 | 2.25× | 384.83 | 14.38 |
| 480 | 234.64 | 107.37 | 2.19× | 387.24 | 24.58 |
| 960 | 249.13 | 126.41 | 1.97× | 396.64 | 62.08 |
| 1600 | 283.37 | 170.97 | 1.66× | 417.52 | 149.70 |

全部 24 对通过 PNG 文件、解析后报告和输入前后摘要对照。首轮四档为 2.35、2.23、1.92、1.67 倍。200 像素复测的峰值约为原版的 3.74%。这个数只针对该预览进程。机械盘还要读取全部原始样本，内存节省不会等比例缩短磁盘等待。

## 原片到成片

12,288 MiB 可选内存预算，自动后端。时间取性能报告的墙钟时间，完整外层调用另有记录。32 张和 24 张各两对，顺序为原、新、新、原。96 张为一对，先原后新。每批独立检查全体输入 SHA-256、配方、逐帧报告、选中帧数、参考帧下标、裁切范围和以下五个产品的完整文件 SHA-256。

- `stack-linear.fits` 与 `stack-background.fits` 用来判断线性叠加和背景阶段是否漂移。
- `rejection-high.fits` 与 `rejection-low.fits` 核查剔除结果，不能只看拉伸后是否相似。
- `developed.tiff` 核查最终编码文件。跨操作系统的独立测试还解码后按 16 位分量比较，区分像素与容器差异。

| 数据集 | 入选 | 参考下标 | 裁切起点和尺寸 | 原版 s | 复测 s | 中间溢写字节，旧新相同 |
|---|---:|---:|---|---:|---:|---:|
| M31 FITS | 30 / 32 | 19 | (4, 1) 2003 × 3744 | 5.579 | 5.443 | 0 |
| 相机 NEF | 23 / 24 | 17 | (136, 40) 5869 × 3953 | 15.735 | 15.890 | 1,216,824,408 |
| 相机 NEF | 84 / 96 | 69 | (445, 112) 5414 × 3801 | 51.846 | 48.511 | 12,167,353,562 |

三批证据都匹配。首轮对应时间为 5.720 → 5.667、17.044 → 17.090、56.843 → 59.630 秒。96 张首轮与 Swift 构建有重叠，两次比较方向相反。24 张复测多 0.155 秒，约 1%。现有样本不能证明大批 RAW 稳定变快。中间溢写为程序记录值，不代表 SSD 全盘物理写入。两组 NEF 可能共享输入，152 指累计条目。

### 复测步骤

先分别在原版和待测版的隔离目录中运行前两条命令。用绝对路径指定两个二进制、四通道样本和从工作区导出的真实配方。每次为结果指定全新目录。对大批次先检查可用空间。配对脚本在每次运行后释放临时大图，保留报告、日志和摘要。基线模式可保留候选输出做逐项复查。

```sh
cmake --preset release -DPHOTONSTACK_ENABLE_IPO=OFF
cmake --build --preset release --parallel 6
ctest --preset release --parallel 3 --no-tests=error --output-on-failure
shasum -a 256 "$OLD" "$NEW"
python3 -B tools/scripts/qa/preview_parity.py "$OLD" "$NEW" "$FITS" --pairs 6 --peak-rss
python3 -B tools/scripts/qa/workflow_parity.py --reference-engine "$OLD" \
  --engine "$NEW" --recipe "$RECIPE" --output "$RUN" --pairs 2 \
  --memory-mib 12288 --verify-inputs
python3 -B tools/scripts/qa/workflow_parity.py --baseline "$RUN/01-reference" \
  --engine "$NEW" --recipe "$RECIPE" --output "$CHECK" \
  --memory-mib 12288 --verify-inputs
```

配方需包含绝对原片路径。`--peak-rss` 只在 macOS 使用。配对脚本报告字段 `differences` 非空即失败。对比时要读首个不一致的阶段，避免用最后一个文件的差异推测上游原因。没有本地实拍时，仍能从仓库运行合成案例、像素比较、桌面操作和界面截图。

## 测试与窗口证据

- 在整合版 `10ddaf9` 上运行 macOS Release CTest，140/140 通过。覆盖 CLI、引擎、内存桥及共享工作台，包含 32 项 CPU 工作进程测试。另运行七组独立图像核验，汇总结果与原版逐字节一致。
- macOS Swift 测试使用 `tools/scripts/test-swift.sh`，给工作台独立的用户目录、模块缓存和临时目录，禁止在真实家目录写入。首轮四个测试目标合计 890 个用例，其中 33 个依赖显式输入或网络的用例默认跳过。额外在隔离目录验证了 RAW、传感器、711 帧审片、M31、超广角、合成解算、标注、光谱目录及回放等。不能将四个目标的总数与单独重跑次数相加。
- Gaia 在线测试只发送合成星场的坐标条件及公开星表编号。原版较大批次请求超时，诊断与修复见下文。小视场在线取得 5 颗星，0 跳过，初次缓存命中 0/2。再以禁止访问网络的下载器打开快照，星数和摘要相同。人工光谱夹具不能替代独立仪器测量。未用合成证据代替指定的 C28 历史归档或独立测量的光谱标定包。
- 共享桌面实际载入六张合成 FITS，进入编辑，进行重放，保存两个版本再打开。比较输入原件、恢复结果与编辑历史。首轮 Windows x64 与 Mac 显影、曲线两份 TIFF 每份 614,400 个 16 位分量完全相同，容器文件字节有差异。Windows 窗口来自隔离 Wine 11 中的 Windows CPython/Tk 与打包工作进程。冻结程序启动、GitHub 原生 Windows 的工作进程和打包检查分别记录，不能把 Wine 屏幕当作原生 Windows 屏幕。
- 原生 Mac 测试宿主使用真实窗口、控件树和窗口内容缓存，只采集自身窗口。中英文、两种外观、两档尺寸、欢迎/导入/审片/基础/高级/工具/错误七场景，共 56 组。与原版相比，首轮和收尾轮均有 56 组控件标识、窗口尺寸和画布几何一致，分别有 43 和 44 组 PNG 完全相同。逐项对照收尾轮其余 12 组，8 组为测试临时路径，3 组为高级界面的浮动工具栏状态，1 组为欢迎页控件色调。另有四组 FITS 调曲线前后与还原、提高对比度、减少动态效果和降低透明度的模拟。后台窗口不覆盖前台键盘焦点、系统权限提示、拖放、色彩显示器切换和真实多显示器布局。

### 实机、打包和实际工程补验

[整合提交 214c90f 的原生 Windows 任务](https://github.com/li-ruida/PhotonStack/actions/runs/53294972325/job/165047596730)通过 32 项工作进程检查、PyInstaller 冻结、解压冒烟和七组图像摘要生成。[Ubuntu 任务](https://github.com/li-ruida/PhotonStack/actions/runs/53294972325/job/165047597164)和两个可移植子集也通过。交叉编译后的 Windows x64 和 Linux ARM64 另与原版 Mac 做七组独立结果比较，摘要文件完全相同。Wine 中模拟短名自动展开也验证了旧版拒绝和新版成功。若文件系统本身保留两套路径拼写，手动混用短名和长名仍可能被严格校验拒绝，此时重开配方并按记录路径选材。

在该提交下构建 Apple Silicon 应用包，核验 Info.plist、包内主程序与工作进程、嵌套签名及动态库引用。随包 CLI 与同次构建的 CLI 文件相同，并通过七组图像比较。构建使用本地 ad hoc 签名。收尾复查包括 140 项 CTest 和真实合色窗口。

32 帧实拍工程以旧 JSON 和 SQLite 两种形式保存重开。旧 JSON 直接通过原有全幅导出测试。SQLite 在首轮测试准备时缺少原测试要求的独立 `recipe.txt`，该格式内嵌配方。因此另做隔离验证，先比较工程、报告与重用凭据三个位置的配方，再以同样的守卫阻止重新堆栈及向测试目录外写文件。两次仅调用降噪和转换，生成相同的 2003 × 3744、16 位 TIFF，SHA-256 为 `72eca308d9dd6ba83ef510029d6f18c9ac5da96e3b1cc4644570667c67bddd6e`。32 张原片均未改变，设置写入次数为零。

### Gaia 大批次下载与离线重开

合成 360 × 360 TAN 视场，中心 (30°, 20°)，像元尺度 0.001°，UTC 日期 2016-01-01。查询返回 30 个候选。旧版空闲上限 60 秒，两次测试均在光谱服务处超时。独立请求同一批公开编号，HTTP 200，122.90 秒才收到首字节，300 秒时只有 171,864 字节，响应尚未结束。只延长空闲时间仍会撞上总时限。

[下载器](../../packages/PhotonStackUI/Sources/GaiaSpectralDownload.swift)对已允许的 XP 光谱端点采用 180 秒空闲和 900 秒总时限。TAP 查表仍为 60 和 300 秒。保留取消、重试次数、每批 40 颗、并行度 2、4 MiB 光谱上限、编号核验及快照格式。代价是光谱服务确实无响应时，首次超时可能多等 120 秒。[离线策略测试](../../packages/PhotonStackUI/Tests/GaiaNetworkTests.swift)检查两种端点及不允许的地址。

隔离实验以空缓存完成在线测试和强制离线重开，用时 408.886 秒，30 颗均可用，缓存命中 0/2。封装成独立配置后的代码使用相同的已验证缓存再执行，用时 0.115 秒，命中 2/2。两份快照的 XML、候选表、XP 数据和星表逐字节相同。星表 SHA-256 为 `52df2acf333eac435f70a2cbdd4601fdccc54e283a251cb9cb125313e2c1e573`。这是一次冷下载与缓存重用的比较，不是新旧版本的计算加速比。线上目录随时间更新，不能永久固定该摘要。

增加网络配置回归后，本地四个 Swift 测试目标合计 891 项。默认 858 项通过，33 项需要显式输入。跨本次各整合阶段单独补跑其中 31 项，仍缺 C28 指定归档和独立光谱实测包。未运行项目不能计为通过。

### 在干净目录重跑

在相同系统版本和屏幕缩放下采集两次，分别指定新的 `QA` 路径。旧版使用原版处理引擎和应用源码，单独带入后台截图所需的 QA 宿主与采集工具。保留 `build-provenance.json` 以核对两端实际使用的程序与 CLI。测试代码见 [窗口采集说明](../../tools/scripts/qa/ui-screenshots.md) 与 [对照脚本](../../tools/scripts/qa/ui_background_audit.py)。

```sh
export PHOTONSTACK_TEST_CLI="$NEW"
tools/scripts/test-swift.sh -j 5
python3 -B tests/portable/parity.py "$NEW"
python3.12 -B tests/desktop/capture_workspace.py "$NEW" "$QA/shared"
app="$(PHOTONSTACK_QA_CONFIGURATION=release PHOTONSTACK_QA_CLI="$NEW" \
  tools/scripts/run-macos-quality-qa.sh --stage-only)"
python3 -B tools/scripts/qa/ui_screenshot_matrix.py --app "$app" \
  --output "$QA/native" --updated-chrome --background-capture
python3 -B tools/scripts/qa/ui_screenshot_matrix.py --app "$app" \
  --output "$QA/curves" --updated-chrome --background-capture \
  --scene curves --verify-fits-curve --size 1120x720
python3 -B tools/scripts/qa/ui_background_audit.py "$BASE/native" "$QA/native"
```

### Windows 解压包重放

[原生测试记录](https://github.com/li-ruida/PhotonStack/actions/runs/53293913614/job/165044317894)中，Windows 工作进程测试通过，解压后的桌面在 HOO 等合色配方重放环节报来源变化。旧代码只对用户选中的路径做解析。相同文件的不同绝对路径写法可以复现误报，例如 Windows 目录短名展开。两边现在都严格解析现有路径。CLI 继续核对文件摘要，已载入记录和重读记录也必须完全相同。[回归](../../tests/desktop/test_layers.py)先检查修改配方必须重开，再检查重开后相同文件可以重放、内容完全一致的另一份副本仍须拒绝。

## 风险与查错顺序

| 现象 | 首先检查 | 必须保留的证据 |
|---|---|---|
| 预览变暗、透明度变化 | 源平面的 BSCALE、BZERO、BLANK、物理范围及像素中心 | 原始浮点位、独立量化预期、请求宽高和 PNG |
| 少一颗星或多一个匹配 | 截断处相同通量的坐标次序，之后再看变换 | 原星表、入选索引、逐帧报告、仿射参数、剔除图 |
| 切换图像后提示旧错误 | 请求完成时的选中行和任务状态 | 过期成功、过期失败、当前失败三个路径 |
| 旧工程保存后打不开 | 归档产品与清单哈希，修改时间是否被保留 | 原工程字节、旧版本号、替换前后文件摘要及失败原因 |
| 解算成功但工作台拒绝 | 求解器有无诊断、是否存在不完整配方 | 保留失败日志及失败记录，失败时不得残留成功报告 |
| 超大缩放申请内存 | 先查目标宽高、通道乘积和像素容器容量 | 独立的几何测试及错误码。以分配拦截验证超限时不申请 4 GiB 列表 |

仓库自动检查见 [main 对应运行记录](https://github.com/li-ruida/PhotonStack/actions/workflows/ci.yml?query=branch%3Amain)。上游编译器、Python、仓库允许列表和托管运行器均会变化，应按提交查看结果。发布签名、公证、全量相机 RAW 等价性、真实 Windows 图形驱动和任意用户自定义插件不在这些检查的证明范围内。
