# GitHub 开源方案对照

调研日期为 2027 年 1 月 2 日。每一行链接固定到实际读取的提交和源文件。点击项目可核对实现位置。表中最后一列是针对 PhotonStack 的判断。它不表示本版本已经实现了对方的全部特性。

## 如何挑选

从 GitHub 仓库搜索和项目上游文档两条路径交叉查找。搜索词包含 `astrophotography stacking language:C++`、`FITS image viewer astronomy`、`FITS cfitsio`、`RAW photo processing`、`image processing out of core`、`astrophotography registration python`、`non destructive photo editing pipeline` 和 `image processing task graph`。关键词命中中有不相关项目。优先检查上游仓库中直接承担该职责的源码、测试或作者文档，剔除重复镜像、下载站和无法核验的宣传数据。另按工作流环节定向检查成熟实现，避免热门程度替代技术适配性。

下表覆盖 32 个上游，按问题分组，范围包括采集、解码、编辑、测光、计算、工程存储、验证与替代路线。GitHub 的仓库、分支和未公开实现持续变化，无法证明穷尽全部项目。没有把上游速度数字计入本项目结果，也没有搬入这些仓库的源码、训练模型或新增运行时。若将来引入第三方组件，应按具体版本复核再分发条款、二进制依赖、构建工具和数据许可。


## 读取与显示

| 问题 | 上游证据 | 对本项目的取舍 |
|---|---|---|
| FITS 区域访问 | [astropy/astropy](https://github.com/astropy/astropy/blob/bfd04cb9da388a7d7b1905baabdfaa16e06a066f/astropy/io/fits/hdu/image.py#L227) | Section 将读取范围与整张影像分开。借用范围表达，仍逐块扫描全图统计色阶。直接截取局部会漏掉远端亮星。 |
| FITS 格式 | [HEASARC/cfitsio](https://github.com/heasarc/cfitsio/blob/845788f8f84a5fb179e008ed16dd33b1ea984896/longnam.h#L362) | 子区接口适合做独立对照。替换解码器还需逐类核对 BLANK、BSCALE、BZERO、方向和非有限值。这轮沿用已验证的物理值解码器。 |
| 边读边缩小 | [libvips/libvips](https://github.com/libvips/libvips/blob/973c589d27be2c8dd0b4042586580418ae836ed9/libvips/resample/thumbnail.c#L466) | 按目标尺寸决定加载策略。平面浮点 FITS 没有通用的预制缩略层，保留一次顺序读，去掉全幅展开。 |
| 图块缓存 | [AcademySoftwareFoundation/OpenImageIO](https://github.com/AcademySoftwareFoundation/OpenImageIO/blob/4e5d2e79f22c34d5936613d4af2baae54aed1b55/src/include/OpenImageIO/imagecache.h#L92) | 可限制内存与图块粒度。单次缩略图只有一次顺序访问，不建立常驻瓦片池。需多次随机缩放时再测命中率。 |
| 处理流水线 | [darktable-org/darktable](https://github.com/darktable-org/darktable/blob/69237f1f0a3ad7b22647bde4f0aa21d9460ff90d/dev-doc/pixelpipe_architecture.md#L21) | 输入版本、处理顺序和关注区域决定复用边界。预览参数可以切换，科学主片的校验必须独立。 |
| 交互质量 | [RawTherapee/RawTherapee](https://github.com/RawTherapee/RawTherapee/blob/ed85e6628fdc7a7ef305cb8c32c7075f70111abf/rtengine/improccoordinator.cc#L365) | 渲染协调器区分细节需求并传递变更。区分浏览、工作预览和提交，最终出图仍使用原始输入。 |
| 叠加体验 | [deepskystacker/DSS](https://github.com/deepskystacker/DSS/blob/5c810b93c1dd63c09a304b89993646a12c02ec3c/Help/english/userguide.htm#L247) | 显式呈现临时目录和参考帧。验收记录参考、裁切、拒绝图和线性主片，防止只检查最终图。 |
| 相机 RAW | [LibRaw/LibRaw](https://github.com/LibRaw/LibRaw/blob/6629070afae8e0e05b5f1d786c51d4dba202104c/libraw/libraw.h#L220) | 解包、相机缩略图和完整处理有不同含义。保留现有后端与回退，跨端比对从同一份解码数据开始。 |

## 天文处理

| 问题 | 上游证据 | 对本项目的取舍 |
|---|---|---|
| 多帧合成 | [astropy/ccdproc](https://github.com/astropy/ccdproc/blob/e8724797f3a51fc61e7a72cdb61ba9d3d127b404/ccdproc/combiner.py#L1519) | 从内存预算计算分区。传感器帧、参考帧、拒绝工作区同时驻留时，不能只按图像文件大小分配。 |
| 大图投影 | [astropy/reproject](https://github.com/astropy/reproject/blob/81f6ecef5dd34d1c6d3bc26db2f37afc7fd16be0/reproject/_common.py#L41) | 分块调度和磁盘映射可分开。当前投影保持坐标、覆盖率与插值顺序。只有随机访问的工程实测受益才值得引入映射。 |
| 星场对齐 | [quatrope/astroalign](https://github.com/quatrope/astroalign/blob/76077b2583601611f5f8f2d52be47ca481f77ab1/astroalign.py#L257) | 把估计变换与应用变换分开。评估时可冻结同一批变换，独立排查检测、匹配与插值。 |
| 亚像素平移 | [scikit-image/scikit-image](https://github.com/scikit-image/scikit-image/blob/52119f7c079d200725812d32f4c8cfe7be1d2d74/src/_skimage2/registration/_phase_cross_correlation.py#L16) | 局部上采样 DFT 可细化平移。旋转、尺度、低重叠与遮挡仍需星点几何约束，不能全局取代当前配准。 |
| 离线解算 | [dstndstn/astrometry.net](https://github.com/dstndstn/astrometry.net/blob/baed34f655ec12265ba8ca4ac5ba6987f5fa5ac4/solver/solve-field.c#L75) | 明确索引、抽样与覆盖输出选项。保持外部工具适配层，缺索引要明确失败，不能沿用旧的解算结果。 |
| 星源与背景 | [sep-developers/sep](https://github.com/sep-developers/sep/blob/93b3ac52e0f6cb26449204dc8bc8c3cf65602f0f/src/sep.h#L142) | 提取、背景模型和测光可独立验收。将它作为差分基准候选，替换检测器必须重新验证阈值附近的选片。 |
| 孔径测光 | [astropy/photutils](https://github.com/astropy/photutils/blob/548004ff084bf0c35f9b8e1cb4a00c6b6a0629e2/photutils/aperture/core.py#L59) | 精确几何重叠与子像素估计的代价和含义不同。画笔覆盖、测光孔径、全局 Alpha 的容差不能共用。 |

## 计算与调度

| 问题 | 上游证据 | 对本项目的取舍 |
|---|---|---|
| 缩放 | [opencv/opencv](https://github.com/opencv/opencv/blob/1f6d728c70116fd181857fcab515979436826a22/modules/imgproc/src/resize.cpp#L3829) | 库提供多种近似和精确线性插值分支。这里要求与项目原先的浮点权重、覆盖率、边界和顺序一致，因此复用项目采样函数。 |
| 计算调度 | [Halide/Halide](https://github.com/halide/Halide/blob/b7e1b29ec1f9c45c19f422a3f14f14ea5e1c8e3b/tutorial/lesson_08_scheduling_2.cpp#L194) | 调度可以决定中间量活多久。按输出网格留存输入邻点，保持像素公式不变，先不引入代码生成器。 |
| 向量化 | [google/highway](https://github.com/google/highway/blob/09c104a2c48e2e7f60ddb7c76b1b608b7a288254/README.md#L42) | 跨指令集分发能减少架构分支。先去掉多余扫描，保留标量参考。只有指令端成为瓶颈时才对热点逐个验证。 |
| 线程预算 | [uxlfoundation/oneTBB](https://github.com/uxlfoundation/oneTBB/blob/5a6bcec8168f94b8b7974398bc3cd4776ed94e31/include/oneapi/tbb/task_arena.h#L321) | 执行域能限制并发度。现有分帧和行内调度必须共用上限，避免另起一套线程池。 |
| 任务依赖 | [taskflow/taskflow](https://github.com/taskflow/taskflow/blob/cde6cde779a09632cfead404852fe0bcb3d2d0be/README.md#L36) | 任务边显式描述顺序。沿用已有 C++ 配方依赖与缓存身份，避免在 UI 重建第二份依赖图。 |

## 交互与存储

| 问题 | 上游证据 | 对本项目的取舍 |
|---|---|---|
| 异步浏览 | [napari/napari](https://github.com/napari/napari/blob/2c255b0913a9322ef8b120d78fb46ff56acfaef3/src/napari/components/_layer_slicer.py#L208) | 撤销过期切片，完成时再次确认选择状态。能取消的任务及时结束，不能取消时丢弃晚到的显示结果。 |
| 请求合并 | [kean/Nuke](https://github.com/kean/Nuke/blob/47dd2d081fad169f46e99615c9a0a81aba1d4423/Sources/Nuke/Pipeline/ImagePipeline.swift#L20) | 相同解码请求可以合并。只有输入版本、尺寸、颜色与处理域相同的只读请求能共享。取消某个观察者不应撤销已提交的写操作。 |
| 背压 | [apple/swift-async-algorithms](https://github.com/apple/swift-async-algorithms/blob/a3419f034b651723aa72ee13cfed89128b7bc4ef/Sources/AsyncAlgorithms/Channels/AsyncChannel.swift#L12) | 有等待机制的通道能限制生产速度。UI 只保留最新状态，文件提交与失败报告绝不合并或丢弃。 |
| 工程事务 | [sqlite/sqlite](https://github.com/sqlite/sqlite/blob/29779ffc2bc0d96f298a4f6b40618c46472c7898/src/wal.c#L111) | 读者固定观察点，写入先完成再发布。继续使用现有不可变产物与版本归档。大规模多写者索引出现后再评估数据库。 |
| 块式中间件 | [h5py/h5py](https://github.com/h5py/h5py/blob/7ccf284b4b38e70562999a17e125b5a199b5af9a/docs/high/dataset.rst#L172) | 形状应匹配读取窗口。新增容器意味着格式迁移和依赖，单次顺序 FITS 读取不需要这项成本。 |
| 分片存储 | [zarr-developers/zarr-specs](https://github.com/zarr-developers/zarr-specs/blob/4e23adef533123465e7906ada2082ae2ecbdea68/docs/v3/core/index.rst#L518) | 块网格与块键可独立设计。远程按需局部读取才是重点场景，保留现有 FITS 与工程的互通性。 |
| 分块大小 | [dask/dask](https://github.com/dask/dask/blob/c567a74c4f8fbbdd02d6e59595845ee27d02e9cb/docs/source/array-chunks.rst#L43) | 协调计算块和存储块，避免任务调度超过有效工作成本。对超宽行、跨块和最后一个不满块增补测试。 |

## 加速路线与测量

| 问题 | 上游证据 | 对本项目的取舍 |
|---|---|---|
| 跨平台 GPU | [KhronosGroup/MoltenVK](https://github.com/KhronosGroup/MoltenVK/blob/5189f8de86ec365860f63bf1da736815cfaea5cd/README.md#L71) | 可将 Vulkan 映射到 Metal，但会增加着色器、驱动、资源同步验证面。保留 CPU 基准与现有可选 Metal。 |
| 显存和内存预算 | [GPUOpen-LibrariesAndSDKs/VulkanMemoryAllocator](https://github.com/GPUOpen-LibrariesAndSDKs/VulkanMemoryAllocator/blob/0f1a757da579831283413295cc7f3b47eb521c77/README.md#L53) | 显存预算与碎片管理需要单独测量。当前数据流先降低 CPU 工作集，避免引入新 GPU 分配层。 |
| 学习式降噪 | [RenderKit/oidn](https://github.com/RenderKit/oidn/blob/6602ee2ca38a1a2a02135beed8f6e68eed630180/README.md#L10) | 默认模型面向渲染噪声。天文弱信号需要独立的星点与背景真值集，不作默认替换。 |
| 本地推理 | [microsoft/onnxruntime](https://github.com/microsoft/onnxruntime/blob/8cdd8ef2d5ea0705e4bc3fc4d6d0e4cdbd8227f9/README.md#L3) | 跨平台推理可以独立部署，但仍需模型出处、误差基线和资源预算。当前科学链路使用确定性算法。 |
| 性能口径 | [google/benchmark](https://github.com/google/benchmark/blob/ba10395624efe43eb921017b3c5c8f44466a33e5/docs/user_guide.md#L107) | 交替执行、独立预热、重复采样并保留每次记录。整机任务耗时、内核耗时和节省字节数分别报告。 |
