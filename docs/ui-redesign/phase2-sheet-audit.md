# Phase 2：完整弹窗静态审计

审计日期：2026-11-28。比较基线为 Phase 1 提交 `d98e3f0`，对象为当前工作树。本文是源码控制流审计；构建、真实窗口布局、键盘分派和取消时序需要另列运行证据，不能由本表代替。

## 范围和共享约定

- 生产 UI 仍有 **29 个 `.sheet(` 入口、28 种实际内容**。`CalibrationBatchView` 从校准库和校准任务两处呈现。28 种内容各有一个 `ToolSheetShell`，未新增生产弹窗入口。
- 工作树另有 `QA/PhotonStackSheetQAHarness.swift` 的 **1 个 QA 宿主入口**；全目录搜索因此会得到 30 个。它不计入上述生产清单。`ToolSheetShell` 自身的 Preview 也不计入生产使用数。
- 4 个 popover 保持原样：AstroDevelop、ContinuumTone、GreenCast、DisplayGrid；前三者的检查器内嵌工作属于 Phase 3。
- `WorkspaceStorageView` 是检查器内容，不是 sheet，不虚增关闭按钮或入口计数。
- 所有 shell 共用标题、20 pt 外距、非滚动 footer、Esc 关闭按钮、等宽数字和尺寸记忆。初始尺寸为 compact 560×420、standard 880×620、review 1180×780；最小尺寸分别为 560×420、800×540、980×640。尺寸记忆使用按工具 id 区分的 `SceneStorage`；实际缩放/重开恢复仍需原生窗口验证。
- `ToolSheetColumns` 使用弹性左侧预览和 320 pt 可滚动参数栏。校准库、配置库、任务分配等非图像管理页保留原列表/分栏结构。
- `ToolSheetCloseButton` 唯一绑定 `.cancelAction`，并按调用页传入的 `busy` 禁用；`toolPrimaryAction(when:)` 仅在条件成立时使用 `.borderedProminent` 与 `.defaultAction`，否则为 `.bordered`。原有 ⌘. 取消任务和结果对比 Space 切换保留。

下表文件名除特别注明外均位于 `packages/PhotonStackUI/Sources/`。主操作按**当前顶层 sheet 的实际显示分支**计数；父 sheet、隐藏页、未被 `ViewThatFits` 选中的排版候选不与当前界面叠加计数。

## 28 种内容逐项核对

| 内容 / 源文件 | 呈现入口 | 尺寸与最多一个主操作 | Esc、busy 与取消语义 | 固定错误区域 |
| --- | --- | --- | --- | --- |
| DeepSkyRecipeSheet / `DeepSkyControl.swift` | `PhotonStackRootView` | review；处理中 0，否则分析 → 确认堆栈 → 进入后期，互斥 | 关闭仅收起工作台；workspace 任务继续；另有取消处理 | footer：`model.errorMessage`；进度和预检同区 |
| `WorkflowLibrarySheet` | `PhotonStackRootView` | standard；新建时读取步骤 → 保存工作流；运行时检查目标 → 批量运行；分支互斥 | shell busy=`busy`，并保留 `interactiveDismissDisabled(busy)`；后台 batch 生命周期不变 | footer：本地 error / batch.error / model.errorMessage |
| `CalibrationLibraryView` | `PhotonStackRootView` | review；Masters 页 0，Match review 未有当前报告时检查匹配，报告当前时分配并校准 | 关闭及 onDisappear 均 `session.cancel()`；隐藏页继续禁止命中和可访问性 | footer：session.error；Masters 页记录损坏 issue |
| NewProjectSheet / `WorkspaceProjectInspector.swift` | `PhotonStackRootView` | compact；创建项目，保留 `canCreate` / 活动任务约束 | shell 调用原 onCancel；取消不创建项目 | 配置页无独立异步错误状态；原创建/保存确认流程由父工作区处理 |
| `TimeSeriesView` | `WorkspaceAdvancedInspector` | review；无当前结果时测量并保存；report 和 directory 均存在时查看结果文件接管 | busy=`loadingTask != nil || session.busy || model.hasActiveProcessing`；关闭/交互关闭同时禁用；⌘. 取消加载或 workspace 任务 | footer：session.error 与输入要求 |
| `BackgroundReviewView` | `WorkspaceAdvancedInspector` | review；`!session.isCurrent` 更新预览，current 时保存并使用 | busy=`session.busy || saving`；同一表达式限制交互关闭；保存期间不提供任务取消，其他阶段可取消 | footer：session.error |
| `GeneralizedStretchView` | `GeneralizedStretchControl` | review；`!session.isCurrent` 更新预览，current 时保存并使用 | locked=`session.busy || saving || operation != nil`；关闭/交互关闭一致；原等待 operation 后清理不变 | footer：session.error |
| `PlateSolveView` | `PlateSolveControl` | review；`!session.isCurrent` 定位，current 时保存带坐标母片 | locked=`session.busy || saving || operation != nil`；保存期等待；其他阶段可取消 session/operation；原异步清理不变 | footer：session.error，不再随参数区滚动 |
| `SpectralCalibrationView` | `SpectralCalibrationControl` | review；当前结果且 `fit.valid == true` 时保存并使用，否则校准并检查；保存失败拟合证据始终次级 | locked=`session.busy || operation != nil`；关闭/交互关闭一致；⌘. 取消；等待 pending 后清理 | footer：session.error、过期结果提示 |
| `SkyAnnotationView` | `SkyAnnotationControl` | review；未有当前结果时生成/更新，current 时导出标注 | 显式关闭保持可用；onDisappear 取消 operation，等待结束后关闭 session | footer：session.error |
| MaskBrushEditorSheet / `MaskBrushEditor.swift` | `WorkspaceProducts` 图层蒙版入口 | standard；保存蒙版，原有效笔划/图像/工作区可编辑约束保留 | Esc 丢弃局部笔划；保存仍调用 `applyMaskBrushEdits` | footer：`!loading && maskImage == nil` 的读图失败；画布保留对应空状态 |
| `MosaicSeamReportView` | `WorkspaceMosaic` | standard；导出完整审计报告 | 只读报告直接关闭；原 fileExporter 回调不变 | footer：exportError |
| `ResultComparisonView` | `ResultComparisonControl` | standard；0，保持 Fit / 1:1 / 2× / Space 切换 | 直接关闭；原 `.task(id: loadRevision)` 生命周期不变 | footer：error；图像区保留空/加载状态 |
| `BackgroundProtectionEditor` | DeepSkyRecipeSheet | standard；保存保护区，保留 `canApply` 全部约束 | 取消不提交局部编辑；保存仍通过原 `setDeepSkyValue` | footer：failure 与无效坐标提示 |
| `SerImportView` | `WorkspaceToolbar` | compact；导出并导入，文件/范围/inspection/活动任务约束保留 | 元数据 `.task` 随视图取消；开始导入后交给 workspace，再 dismiss | footer：本地 error；后续处理错误归工作区 |
| `XisfExchangeView` | `WorkspaceToolbar` | compact；转换并保存，保留 options 有效性与活动任务约束 | 开始转换交给 workspace 后 dismiss；配置期可关闭 | 没有 sheet 自有异步错误；后续转换错误归工作区；非法序号保留行内提示 |
| `CalibrationMasterImportView` | `CalibrationLibraryView` | standard；保存到母片库，construction 未核验、名称/备注无效时保持禁用 | 显式关闭 `session.cancel(); close()`；busy 时仍禁止系统交互关闭 | footer：session.error |
| `CalibrationMasterBuildView` | `CalibrationLibraryView` | review；currentDraft=nil 时制作并检查，有草稿时保存入库 | 显式关闭 `model.close(); dismiss()`；onDisappear 同样 close；busy 限制交互关闭；停止按钮保留 | footer：model.error |
| `CalibrationConstructionView` | `CalibrationLibraryView` | standard；只读核验操作 Verify original inputs | 显式关闭保持可用；核验 `.task(id:)` 随视图生命周期取消 | footer：error |
| `CalibrationJobView` | `CalibrationLibraryView` | review；无 directory 时开始；未完成时继续校准；complete 且 completed≥3 时进入堆栈；其他已完成情况核对来源 | 显式关闭 `model.cancel(); dismiss()`；busy 限制交互关闭；停止并保留进度语义不变 | footer：原说明 + 全量底层 details；两个错误 identifier 保留 |
| `CalibrationMasterReviewView` | `CalibrationLibraryView` | standard；保存检查记录 | busy 保存事务期禁止关闭和交互关闭，等待事务完成 | footer：error；审阅历史完整可滚动、可选择复制 |
| `CalibrationDeclarationView` | `CalibrationLibraryView` | standard；保存修正副本 | busy 写副本/审计事务期禁止关闭和交互关闭 | footer：error 与已保存位置 |
| `CalibrationBatchView` | `CalibrationLibraryView`、`CalibrationJobView`，共 2 入口 | standard；未创建时保存批处理；未完成时运行/继续；完成后查看结果文件夹 | busy 禁止关闭和交互关闭；停止仍调用 model.cancel() 并保留进度 | footer：model.error；各组失败原因仍保留在结果列表 |
| `CalibrationQualityView` | `CalibrationLibraryView` | standard；无 directory 时检查并保存；有结果时查看文件 | busy 检查和保存事务期间禁止关闭和交互关闭 | footer：error |
| `CalibrationStackProjectView` | `CalibrationJobView` | standard；created=nil 时保存新项目，created 后打开项目 | 显式关闭 model.cancel()；busy 限制交互关闭；onDisappear 取消不变 | footer：model.error |
| `SpectralProfileLibraryView` | `SpectralCalibrationView` | standard；使用已核验、未归档的配置；其余库操作次级 | 显式关闭保持可用；onDisappear 取消 operation | footer：error；损坏记录仍保留列表状态 |
| `SpectralNarrowbandProfileView` | `SpectralProfileLibraryView` | compact；创建并检查，成功回调后关闭 | 显式关闭取消 operation；onDisappear 再取消；原创建生命周期不变 | footer：error |
| `GaiaCatalogDownloadView` | `SpectralCalibrationView` | standard；current=false 时查询并保存；当前 field/query 与结果匹配时使用星表 | operation 存在时禁止关闭和交互关闭；⌘. 取消；退出取消 operation | footer：error、下载进度与取消 |

### 主操作边界

上述条件分支没有发现同一顶层 sheet 同时出现两个 prominent。新建项目、编辑审阅、元数据声明、SER/XISF、窄带配置等原流程本来就是一次保存/提交事务，不人为拆成新的模型阶段。测光、母片质量检查和 Gaia 查询本身写出结果，结果存在后分别交给查看文件或使用星表。只读对比页面可以没有主操作。

科学工具的 current 判断继续来自既有 session；不是仅检查“有旧结果”。SPCC 还要求拟合有效。工作流捕获的 draft 和目标检查的 ready 沿用原失效规则，名称、选项或目标变化仍使对应结果失效。

## Identifier 契约

基线在 `packages/PhotonStackUI/Sources` 和 `apps` 中有 **339 个不同的直接字符串 identifier 模式**，包括动态插值/拼接前缀。本轮逐个核对字符串和调用位置：没有删除原契约。现有直接调用中剩 336 个，以下 3 个只是迁入组件参数，运行时仍挂到原角色控件：

| 原契约 | 新承载路径 |
| --- | --- |
| `calibration.job-close` | CalibrationJobView → `ToolSheetShell.closeIdentifier` → ToolSheetCloseButton |
| `calibration.stack-close` | CalibrationStackProjectView → `ToolSheetShell.closeIdentifier` → ToolSheetCloseButton |
| `calibration.job-error-details` | CalibrationJobView → `StatusBanner.detailsIdentifier` → DisclosureGroup |

`calibration.include.`、`calibration.job-\(id)-\(role)`、`calibration.stack-group.\(group.id)`、`photometry.star.\(star.id)`、`mosaic.seams.\(after ? "after" : "before").\(index)` 等动态契约仍在各自源文件；helper 接收的参数型 identifier 也保留。新增 QA fixture identifier 不作为生产契约替代。只用 `rg 'accessibilityIdentifier\("'` 比较会把上述参数迁移误报为删除。

## Esc、任务与错误状态

11 种内容按原事务规则在忙碌时禁用 shell Close：WorkflowLibrary、TimeSeries、BackgroundReview、GHS、PlateSolve、SPCC、Gaia、CalibrationMasterReview、CalibrationDeclaration、CalibrationBatch、CalibrationQuality。它们完成或取消任务后才可按 Esc 关闭；不能宣称“所有状态按 Esc 均立即关闭”。

另有 CalibrationMasterImport、CalibrationMasterBuild、CalibrationJob、CalibrationStackProject 四种内容保留 busy 时的 `interactiveDismissDisabled`，同时允许显式 Close 执行原取消路径。共 **15 处原交互关闭限制表达式**保持对应语义。DeepSky 关闭工作台不取消 workspace 处理；SkyAnnotation、SpectralProfile、SpectralNarrowband 等沿用既有退出清理。模型私有任务没有被 shell 接管。

各 sheet 自有操作错误均在 footer 呈现。StatusBanner 保留完整原始文本，长内容提供折叠详情、最大 120 pt 滚动详情和复制；CalibrationJob 的两层错误契约完整保留。行内参数有效性、坏像素候选、拟合失效、分组部分失败等证据仍在其数据上下文内，未当作可丢弃提示删除。

WorkspaceStorage 已改用有错误语义且可关闭的 StatusBanner，修复原 secondary 文本弱化；它仍在检查器父滚动结构内，**本阶段不把它计为主窗口固定非滚动错误区**。主检查器布局调整属于 Phase 3。

## 业务边界与证据保留

- 修改范围没有进入 C++、CLI 算法、AppCore 持久化类型或 WorkspaceModel 实现。`CalibrationBatchSession`、`CalibrationStackProjectSession` 位于迁移文件中的类定义与基线逐字一致。
- 对迁移文件中的命名函数做去空白比较，变化限于返回 View 的行、字段、结果详情、操作栏等展示 helper；save / run / load / import / export / choose 等执行函数及原任务取消/等待清理未改变计算或写盘逻辑。内联按钮闭包搬到 footer 后仍调用原函数和参数。WorkflowLibrarySheet 中 WorkspaceModel 的导出扩展未变。
- `CollapsibleInspectorContent` 及测高 PreferenceKey 从 WorkspaceInspector 搬到共享 InspectorSection 文件，原测高、命中、可访问性和 reduce-motion 动画逻辑复用。
- 所有校准来源路径、SHA、制作参数、偏置声明、修改原因/历史和质量数据保留。SPCC 留出证据、失败拟合保存、GHS 线性/显示域说明、PlateSolve 索引/留出限制、Gaia 溯源与跳过理由、拼接采样范围与保真限制仍可访问。折叠改变默认呈现，不删除科学限制。
- 本阶段实现基础组件；CanvasHUD/Toast 的主工作区全面接线、窗口合并、检查器信息架构和 120 pt 画布增高不在本表中提前宣称完成。

## 本轮发现与验证边界

源码审计发现并已复查修复：测光结果后主操作交接、WorkflowLibrary 主操作及管理按钮的禁用原因、MaskBrush 读图失败固定提示与边界禁用原因、DeepSky 分析/堆栈与次级控件禁用原因、BackgroundProtection 和 ResultComparison 禁用说明。

条件式主操作 tooltip 的 Return 误导已修复并复查：BackgroundReview、GHS、PlateSolve、SPCC、SkyAnnotation、Gaia、TimeSeries、WorkflowLibrary 共 16 处 help 仅在当前可操作 primary 分支标记 Return；TimeSeries 的 Previous result 和已有 draft 时的 Read steps 不再误标。修复只涉及 help 表达式，action、disabled 和 toolPrimaryAction 条件不变，8 文件语法解析通过。本文不把静态 shortcut 声明当作真实键盘分派验证。

最终运行补充：全部 28 种真实弹窗在英文暗色 fixture 下完成最小尺寸、实际拖动、两次 Esc 与按实际尺寸重开验证，112 张图片独立校验通过；主场景中英/深浅 56 张逐图复核通过。完整 Swift 套件和默认 GUI 构建通过，见阶段报告。尚未逐种覆盖忙碌保存事务、嵌套 sheet 的所有默认按钮分派，以及每种外部工具从计算到成功/修改失效的全过程；不将源码条件审计当成这些流程的实际操作证据。

运行验证状态：**待填写**。首轮真实 QA 在 NewProject 检出了窗口尺寸累加问题，共享 shell 正在修复与回归；本表不会据静态审计提前关闭该问题，也不提前宣称全部实际 resize / Esc 已通过。最终运行状态应链接阶段总报告中的日志和截图。

## 可复核命令

```sh
git diff d98e3f0 --stat
rg -n '\.sheet\(' packages/PhotonStackUI/Sources apps/PhotonStackMac/Sources
rg -n 'ToolSheetShell\(' packages/PhotonStackUI/Sources
rg -n 'toolPrimaryAction|borderedProminent|cancelAction|interactiveDismissDisabled' packages/PhotonStackUI/Sources
rg -n 'closeIdentifier|detailsIdentifier|accessibilityIdentifier' packages/PhotonStackUI/Sources/CalibrationJobView.swift packages/PhotonStackUI/Sources/CalibrationStackProjectView.swift packages/PhotonStackUI/Sources/DesignSystem
git diff --check
```

计数时从 sheet 搜索结果剔除 `Sources/QA/`，从 shell 搜索结果剔除设计系统 Preview。完整文件清单见 [phase2-files.md](phase2-files.md)；构建和截图结论应由阶段总报告链接实际日志与图片。
