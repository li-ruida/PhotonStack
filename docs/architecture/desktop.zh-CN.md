# 共享桌面工作台的文件核验与任务调度

Windows 和 macOS 共用 Python 工作台与同一份工程格式。CLI 负责解码、像素计算和输出报告，工作台只处理路径、作业生命周期和版本记录。以下调研以源代码的固定提交为准。

## 开源实现与选择

| 项目 | 可借鉴的机制 | 在 PhotonStack 中的边界 |
| --- | --- | --- |
| [darktable 5.0.0 的 mipmap cache](https://github.com/darktable-org/darktable/blob/12d9454a6cd2143dc703e6dd78b5349f0242cb8c/src/common/mipmap_cache.c#L845-L914) | 图像标识和预览尺寸共同区分请求，读取与预取走不同路径。 | 仅缓存显示 PNG。同一文件的不同预览尺寸分别请求，全幅导出、蒙版和科学像素始终交给引擎。 |
| [Go x/sync v0.11.0 的 singleflight](https://github.com/golang/sync/blob/fe3591bd8a96873abc98bb9d2d5c62f27efca3e9/singleflight/singleflight.go#L91-L163) | 按键合并正在执行的请求，锁只保护登记和清理，任务结束即删除登记。 | 只为同一已核验版本、同一预览尺寸共享生成任务。每次新请求仍检查文件版本，失败后可重试。 |
| [napari 0.5.5 的 LayerSlicer](https://github.com/napari/napari/blob/b2edccd6e40e04467ccfeec0257c2160783f7187/napari/components/_layer_slicer.py#L159-L247) | 新请求完全替代旧请求时，才取消尚未开始的任务。 | 主界面只需要当前进度，允许合并显示更新。逐帧配准结果、处理错误、确认和最终报告必须完整送达。 |
| [Borg 1.4.0 的文件缓存](https://github.com/borgbackup/borg/blob/8b7cce3b7c30900df194a19e4ad7900856ed0689/src/borg/cache.py#L990-L1038) | 按大小、inode、时间检查变更，写回缓存时还[处理时间粒度不足的情况](https://github.com/borgbackup/borg/blob/8b7cce3b7c30900df194a19e4ad7900856ed0689/src/borg/cache.py#L617-L635)。 | 不持久化原片哈希缓存。Windows 的创建时间和可恢复的修改时间不足以证明原片未变。重放、重连和发布时仍需按原规则验证。 |

## 实施与失效条件

- 工程载入。`Project.settings` 仅在有按文件标记的记录时解析原片身份。保存版本时，第一个本地校准帧才触发素材索引构建。最终保存仍会解析并校验整个工程。打开历史版本时先检查分析报告与有序亮场是否匹配，再一次性填好表格并恢复选择。
- 文件版本。`source_version` 在 Windows 和 Linux 上都计算 SHA-256，其他平台的变更时间落在整毫秒时也执行完整哈希。Linux ARM64 测试机曾在同一个 4 毫秒刻度内改写等长数据。该时钟的刻度有时偏移 1 纳秒，仅用整毫秒对齐判断会漏检。版本核验在 Linux 上会增加文件读取量。对细粒度时间戳，`content_digest` 还要确认读取到的文件代号与调用者先前观察的一致。外部文件仍可能在检查后改变，任务发布前保留重新核查。版本号与工程中的存储格式不变。
- 归档复用。同工程保存新版本时先检查文件身份、大小和时间戳。Windows、Linux 和变更时间落在整毫秒的卷再对每份复用的副本计算一次 SHA-256，校验摘要和文件版本后才允许写入历史。macOS 的细粒度时间戳仍走原有快速检查。另存工程沿用复制时的校验。
- 编辑与合成。原生 FITS 重放的第一步用同一份 `inspect` 报告检查 RGB 通道和线性色彩空间。合成任务把已观察的文件版本交给重放，首步解码前与发布前都再次比对。合成记录沿用重放返回的原片摘要，另外验证全幅中间图摘要。原样导出兼做记录时，仅对副本做一次哈希并核对引擎报告及原片摘要。
- 预览。`Worker` 按绝对路径、文件版本、宽和高合并正在生成的预览，解码和等待都在锁外完成。发起者和等待者都会再次核验版本。出错时所有等待者收到失败，下一次可以重试。继续限制最多 8 张、每张 2 MiB 的 PNG。Windows 和 Linux 浏览大于 4 MiB 的图像时跳过缓存，也不合并这些请求。用于编辑的预览仍需验证文件版本。
- 界面任务。`watch_task` 在 Tk 主线程观察单个任务。预览首次轮询从 50 或 60 毫秒改为 4 毫秒，再逐渐回到 50 毫秒。深空、拼接、图层合成和重放每个任务只保留最近一条可替换的显示进度，配准逐帧记录仍逐条处理。界面更新出错不会提前解锁正在运行的任务。切换亮场后，已过期的预览不会显示图片或错误弹窗。当前预览失败仍会提示。

## 测量方法与结果

基线为 `5cc4ce7` 的桌面端。两版使用相同 macOS 26.6.2 arm64、Python 3.12.13 和发布版 0.2.2 CLI，CLI 的 SHA-256 为 `99d521f174fa432753907b31fe2cd17ea3dd2bce26182223bb1073e99055f1bd`。按旧、新、新、旧的顺序交替两轮，每个进程预热一次后测七次取中位值，表中为四个进程分别测得的中位值的中位数。

| 操作 | 基线耗时 | 本次耗时 | 可独立核对的工作量 |
| --- | ---: | ---: | --- |
| 仅恢复无标记工程设置 | 35.811 ms | 0.009 ms | 逐帧身份查询 1,024 → 0 次 |
| 打开工程并恢复设置 | 72.021 ms | 37.595 ms | 仍包含 SQLite、文档摘要和素材一致性校验 |
| 同工程保存新版本 | 82.774 ms | 50.667 ms | 无校准帧时，素材身份表遍历 2 → 1 次 |
| 重放原生 FITS 比例裁切 | 15.759 ms | 10.685 ms | CLI 调用 3 → 2 次 |
| 同一图像六个并发预览请求 | 16.106 ms | 9.375 ms | CLI 调用 6 → 1 次 |

工程数据使用 1,024 条本地路径，无手工标记、校准帧或归档成片。首张为 256 × 192 RGB FITS，其余为空文件，仅用于测路径与工程操作。预览测试每轮清空显示缓存，同时请求 180 × 120 的缩略图。这是并发压力场景，界面正常串行查看图片时不会获得相同收益。测试未模拟冷盘读取、网络盘或真实相机文件吞吐，不代表堆栈算法提速。各次裁切输出 SHA-256 均为 `6465df0ef794b6b63e1755b1b02e2bab58a01c41892ceb7ef1c7db97e4f5b5dd`。

复现时将 `CLI` 指向同一个引擎可执行文件，在仓库根目录执行以下命令。

```sh
old="$(mktemp -d)"
git archive 5cc4ce7 apps/PhotonStackDesktop | tar -x -C "$old"
for desktop in "$old/apps/PhotonStackDesktop" apps/PhotonStackDesktop apps/PhotonStackDesktop "$old/apps/PhotonStackDesktop"
do
    python3.12 -B tests/desktop/benchmark_io.py "$CLI" --desktop "$desktop"
done
```

## 回归验证

macOS 上的 17 个桌面测试脚本均通过，包含实际 Tk 事件循环。上述性能数据只对应这台 Mac。Windows 的原生实机耗时仍需单独测量。

- `test_project.py` 和 `test_workspace.py` 核对原片身份、报告顺序、版本选择和表格刷新次数。测试还验证同一时钟刻度的等长改写不能提交新工程版本，以及切换亮场前后的预览失败提示。`test_worker.py` 覆盖同一时钟刻度改写、并发失败后重试，以及旧预览尚未完成就更换源文件的情况。Linux ARM64 虚拟机还分别连续运行批量配准和图层合成测试各 18 次，全部通过。
- `test_edit_jobs.py`、`test_edit_replay.py` 和 `test_composite_jobs.py` 分别核对原样导出、单色与非线性 FITS 拒绝条件、输入版本失效和原片摘要读取次数。
- macOS 可选执行 `python3.12 -B tests/desktop/capture_workspace.py "$CLI" "$NEW_DIRECTORY"`。脚本使用本机 Tk 和 AppKit，仅保存本测试进程的内容视图，需要已安装 clang。它在临时目录生成六张 480 × 320 合成星场，运行 CPU 分析、堆栈、工程保存与重开、单图曲线、撤销与重做、全幅重放和第二版保存重开。测试检查所有原片未改动，重放与编辑生成的 TIFF 及工程副本逐字节一致。截图目录需为新路径，系统时间和临时文件名会让截图摘要随运行改变。
