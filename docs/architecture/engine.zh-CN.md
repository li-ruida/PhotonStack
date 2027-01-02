# 引擎中的多尺度与背景降噪

## 任务范围

以 `5cc4ce7d7486782648fbce79f6280bbf2ee15706` 为对照。两条 CPU 路径都在深空叠加之后运行，都对平面做逐尺度的五点 B 样条平滑。背景降噪对保护权重和三个颜色通道分别做四个尺度，共 32 次整平面方向卷积。多尺度降噪有 1 至 6 个尺度，可为各分量另外处理噪声参考图。两者可以共用遍历和边界处理。前面的原片解码、测星、配准、叠加与分析缓存内容都不需要变化。

## 参考源码和取舍

- darktable 5.0.0 [bspline.h](https://github.com/darktable-org/darktable/blob/12d9454a6cd2143dc703e6dd78b5349f0242cb8c/src/common/bspline.h#L106-L170) 将垂直读地址移到行级并复用行缓冲，源文件采用 [GPL-3.0-or-later](https://github.com/darktable-org/darktable/blob/12d9454a6cd2143dc703e6dd78b5349f0242cb8c/LICENSE)。可以借鉴行级寻址。它采用边缘复制，先竖后横，还可裁掉负值。这里保留原来的反射边界、先横后竖和科学图负值。
- OpenCV 4.11.0 [行和列接口](https://github.com/opencv/opencv/blob/31b0eeea0b44b370fd0712312df4214d4ae1b158/modules/imgproc/src/filterengine.hpp#L60-L102) 将水平边界插值放到行滤波器外。[通用与对称核分支](https://github.com/opencv/opencv/blob/31b0eeea0b44b370fd0712312df4214d4ae1b158/modules/imgproc/src/filter.simd.hpp#L2386-L2545) 展示了相邻像素并行和对称样本合并。[仓库许可证](https://github.com/opencv/opencv/blob/31b0eeea0b44b370fd0712312df4214d4ae1b158/LICENSE) 为 Apache-2.0。本项目可以让编译器并行处理相邻输出，不能先相加对称位置的像素，因为这会改变浮点求和次序。

这些项目都只用作设计参考。这里沿用本项目的因子、线程池和数据结构，无外部源码移植或新增依赖。

## 计算约束

- 卷积核从左到右或从上到下依次取 `[1,4,6,4,1]/16`，每个方向从双精度的正零开始累加，写入临时数组时舍入成 float。背景降噪的乘积为 double，多尺度路径的乘积先按 float 舍入。两种乘积不能混用。
- 反射不重复边界像素。轴长为 1 时只取索引 0。窄图在大步长下可能跨越边界多次。水平内部区间使用常量偏移，边缘仍按周期反射。垂直行指针每行只计算一次。
- 保留完整覆盖、输入有效性、蒙版保护、噪声参考范围和所有阈值。逐平台与原实现比较每个输出样本的二进制表示，包括正负零。测试不放宽现有容差。

## 中位数的精确选择

每个尺度的每个颜色分量都要找两次中位数。OpenCV 4.11.0 的[两级直方图中值滤波](https://github.com/opencv/opencv/blob/31b0eeea0b44b370fd0712312df4214d4ae1b158/modules/imgproc/src/median_blur.simd.hpp#L90-L159) 先定位粗区间，再找精确值。NVIDIA CCCL v2.8.2 中 [CUB 浮点键处理](https://github.com/NVIDIA/cccl/blob/207d20fb6a4165fcd2551bcf2f04b8a5ea40829f/cub/cub/util_type.cuh#L926-L947) 说明如何按有符号浮点数值顺序排列位模式，见 [CUB 的 BSD-3-Clause 许可证](https://github.com/NVIDIA/cccl/blob/207d20fb6a4165fcd2551bcf2f04b8a5ea40829f/cub/LICENSE.TXT)。这里不采用滑动直方图、CUDA 或近似分位数。可以按 float 的高位缩小候选集，在候选区间内对原样本继续执行 `nth_element`。对非有限样本和可能含正负零的目标区间保留完整的基线选择路径。

中位数继续取下标 `n / 2`，偶数个样本时取较大的中间值。降噪阶段按步长抽样，最多 399,999 个样本。样本数低于 32,768 或目标区间占到约八分之一时继续用整组选择。对于其他分布，高 12 位计数只用来定位区间，减去更小区间的样本数得到区间内的秩。排序不跨越区间边界，候选值从未量化。强度、采样步距、中位数绝对偏差系数沿用原值。

## 缓冲区和结构保护

- 背景降噪只读取半径 1 和 6 的方框平均值。单行所需积分行的并集为 `[y-6, y+7]`，因此保留最多 14 行即可。按原顺序构建积分图，落在图像之外的方框按原窗口裁切。亮点周围固定的 21×21 权重只计算一次，蒙版权重和颜色通道共用平滑临时区。
- 多尺度降噪先累计每行的命中数，再按行带并行滚动。半径为 2 到 64，水平窗口至多 129 个命中，二维窗口至多 16,641 个命中。滑动时先移除过期行再加入新行，编译时检查水平 8 位、二维 16 位无符号计数的容量。亮度和色度在同一像素、同一尺度的窗口面积相同。保护权重 `float(min(1, 8.0 * hits / area))` 单调不减，因此可以先取命中数的最大值再计算一次权重。色度无需另存整幅权重图。
- 以 2003×3744 实拍输入为例，背景峰值检测的积分图从 60,039,840 字节缩至 224,448 字节。四个尺度均生成亮度保护时，相关数据从 119,987,712 字节缩至 59,993,856 字节。这些数字按单项数组元素计算，不能相加解释为整机内存节省。
- 两个新头文件仅用于后处理，在 `AnalysisIdentity.cmake` 中沿用两个调用方已有的分类，避免使处理前的分析检查点失效。

## 回归与复现

与现有降噪测试一起运行的 `photonstack_denoise_kernel_tests` 用完整排序对照中位数，用逐样本反射对照两个精度的平滑，用独立二维积分图对照结构计数。包括 32,767、32,768、32,769 和 399,999 个样本，负零、无穷值、重复值、最大窗口、窄图、短行带及等于阈值的情况。

```sh
cmake -S . -B build/integration -DCMAKE_BUILD_TYPE=Release -DPHOTONSTACK_ENABLE_IPO=OFF
cmake --build build/integration --parallel 4 --target photonstack_denoise_kernel_tests \
  photonstack_multiscale_denoise_tests photonstack_background_denoise_tests \
  photonstack_deep_sky_workflow_tests
ctest --test-dir build/integration --output-on-failure \
  -R 'photonstack_(denoise_kernel|multiscale_denoise|background_denoise|deep_sky_workflow)_tests'
```

下面的 macOS 命令从有基线提交历史的本地仓库取出两个旧实现，单独改名编译，和候选实现共用相同的输入及线程池。基准只测 `apply`，计入输入检查、结果复制和临时内存分配。每一对结果在计时结束后逐字节比较全部浮点样本。每项先预热一对，再交替先后顺序，使用各自的中位数。合成图和蒙版由固定种子生成。实拍图使用相同的合成蒙版，背景强度 0.8，多尺度强度分别为 0.6 和 0.8，共四个尺度。这里不计 FITS 读取、实际蒙版生成和最终导出。

```sh
sh -eu <<'SH'
out=build/engine-check
mkdir -p "$out"
src=tests/engine/DenoiseComparison.cpp
flags="-std=c++20 -O3 -DNDEBUG -Iengine/include -Iengine/src"
old="-DPHOTONSTACK_DENOISE_BASELINE -DBackgroundDenoiser=BaseBackground -DMultiscaleDenoiser=BaseMultiscale"
for name in BackgroundDenoiser MultiscaleDenoiser; do
  git show 5cc4ce7:engine/src/$name.cpp > "$out/$name.cpp"
  c++ $flags $old -c "$out/$name.cpp" -o "$out/old-$name.o"
done
c++ $flags $old -c "$src" -o "$out/old-call.o"
c++ $flags "$src" "$out"/old-*.o build/integration/engine/libphotonstack_engine.a \
  build/integration/libphotonstack_workflow.a -framework Accelerate -framework CoreFoundation \
  -framework CoreGraphics -framework CoreImage -framework Foundation -framework ImageIO \
  -framework Metal -o "$out/compare"
"$out/compare" 5
"$out/compare" 5 7
"$out/compare" 1 5
if [ -n "${M31_FITS:-}" ]; then "$out/compare" 5 5 "$M31_FITS"; fi
SH
```

`M31_FITS` 是可选的本地 `stack-background.fits`，SHA-256 为 `586f75700d2e3bc5d86257ed0e56e79745f00ee3bb6d1a189ca66e86084c5b3c`。该实拍文件不随仓库分发。没有它也能重复全部合成图比较。

## 实测

Apple M5 Pro，macOS arm64，Apple Clang 21.0.0，Release，关闭 IPO。下表给出单次算子的毫秒中位数，倍数为两列原始中位数之比。

| 输入 | 最大工作线程 | 计时轮次 | 算子 | 基线 ms | 本次 ms | 加速比 |
|---|---:|---:|---|---:|---:|---:|
| 合成 1537×1027 | 5 | 7 | 背景 | 45.91 | 21.95 | 2.09× |
| 合成 1537×1027 | 5 | 7 | 多尺度 | 59.76 | 39.84 | 1.50× |
| 合成 1537×1027 | 1 | 5 | 背景 | 109.10 | 40.82 | 2.67× |
| 合成 1537×1027 | 1 | 5 | 多尺度 | 113.33 | 84.19 | 1.35× |
| M31 2003×3744 | 5 | 5 | 背景 | 200.65 | 107.13 | 1.87× |
| M31 2003×3744 | 5 | 5 | 多尺度 | 179.33 | 125.47 | 1.43× |
| M31 复测 | 5 | 11 | 背景 | 195.94 | 98.27 | 1.99× |
| M31 复测 | 5 | 11 | 多尺度 | 217.24 | 159.65 | 1.36× |

复测命令为 `build/engine-check/compare 5 11 "$M31_FITS"`。M31 每次对比 29,996,928 个 float 样本，差异数均为零。耗时受并发负载影响，11 轮中多尺度基线范围为 183.22 至 291.38 ms，候选范围为 137.09 至 239.65 ms，两个区间有重叠。整条叠加流程的加速比取决于用户是否开启这两步及其耗时占比。

macOS 的 4 项 CTest 均通过。另在 macOS arm64、x86_64 Rosetta 关闭浮点收缩、arm64 AddressSanitizer 与 UndefinedBehaviorSanitizer、Windows x64 Zig 0.14.1 与 Wine 11 隔离环境下分别比较同一平台的新旧实现。每组覆盖 33 种图像及蒙版组合，各测试 1 个背景降噪和 9 个多尺度配置，共 330 次，所有结果逐位一致。Windows 还单独运行了内核和背景回归测试。模拟环境只用于验证结果，表格仅列原生 macOS 数据。Windows 原生性能仍需实机验证。
