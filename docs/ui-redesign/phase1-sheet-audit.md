# Phase 1 Sheet、Esc 与主按钮审计

2026-11-28 源码审计。当前 `packages/PhotonStackUI/Sources/` 与 `apps/PhotonStackMac/Sources/` 有 **29 个 `.sheet(` 入口、28 种实际内容**；CalibrationBatchView 从两处呈现。另有 4 个 popover。以下为静态控制流核对，不宣称已逐个在真实窗口按 Esc，也不把忙碌中的禁止关闭误记为缺少快捷键。

共享 `ToolSheetCloseButton` 在 `ToolSheetControls.swift:18` 定义：Close + `.keyboardShortcut(.cancelAction)` + `.disabled(busy)`。表内“直接绑定”指各自 Close/Cancel 按钮上的同一 `.cancelAction`。SwiftUI 原生文件面板和确认对话框不计入 `.sheet` 数量。

| 实际 sheet 内容 | 呈现入口 | Esc 来源 | 忙碌和取消语义保留 | 同时 prominent 上限及操作 |
| --- | --- | --- | --- | --- |
| DeepSkyRecipeSheet | PhotonStackRootView | DeepSkyControl.swift:61 直接 .cancelAction | 关闭只收起工作台，既有 workspace 任务继续；取消处理另有按钮 | 0–1：运行时无 prominent；否则 analyze / confirm-stack / continue-finishing 互斥，内部导入和成图复查已降级 |
| WorkflowLibrarySheet | PhotonStackRootView | WorkflowLibrarySheet.swift:36 直接绑定 | 本地 busy 时禁用关闭并阻止交互关闭；已启动 batch 沿用原 workspace 生命周期 | 0–1：creating 中 save-workflow 与 !creating 中 run-workflow 互斥 |
| CalibrationLibraryView | PhotonStackRootView | CalibrationLibraryView.swift:46 直接绑定 | 显式关闭调用 session.cancel()；onDisappear 同样取消 | 0–1：仅 Match review 的“检查匹配”；隐藏页同时禁用命中/可访问性 |
| NewProjectSheet | PhotonStackRootView | WorkspaceProjectInspector.swift:101 直接绑定 onCancel | 关闭不创建项目；主按钮仍受 canCreate/hasActiveProcessing 约束 | 1：project.new.create；既有 Return 默认操作 |
| TimeSeriesView | WorkspaceAdvancedInspector | 共享 ToolSheetCloseButton | busy=loadingTask/session.busy/model.hasActiveProcessing 时禁用关闭及交互关闭；⌘. 取消加载或 workspace 任务 | 1：photometry.run |
| BackgroundReviewView | WorkspaceAdvancedInspector | 共享 ToolSheetCloseButton | session.busy 或 saving 时禁用关闭；非保存阶段提供 ⌘. 取消，保存等待完成 | 1：background.save-result |
| GeneralizedStretchView | GeneralizedStretchControl | 共享 ToolSheetCloseButton | session.busy/saving/operation 时禁用关闭；非保存阶段提供 ⌘.；退出清理等待既有 operation | 1：ghs.save |
| PlateSolveView | PlateSolveControl | 共享 ToolSheetCloseButton | session.busy/saving/operation 时禁用关闭；非保存阶段提供 ⌘.；保留既有清理 | 1：plate-solve.save |
| SpectralCalibrationView | SpectralCalibrationControl | 共享 ToolSheetCloseButton | session.busy/operation 时禁用关闭和交互关闭；⌘. 取消 session/operation | 1：结果当前且 fit.valid 时 spcc.use；否则 spcc.run，条件互补 |
| SkyAnnotationView | SkyAnnotationControl | SkyAnnotationView.swift:31 直接绑定 | 显式关闭可用；onDisappear 取消 operation 并等待后关闭 session | 1：sky-annotation.save |
| MaskBrushEditorSheet | WorkspaceProducts / 图层蒙版入口 | MaskBrushEditor.swift:286 直接绑定，本阶段新增 | 取消仅丢弃局部笔划；保存仍调用既有 applyMaskBrushEdits 与原权限判断 | 1：保存蒙版按钮 |
| MosaicSeamReportView | WorkspaceMosaic | MosaicSeamReportView.swift:24 直接绑定 | 只读报告；直接关闭 | 0 |
| ResultComparisonView | ResultComparisonControl | ResultComparisonView.swift:109 直接绑定 | 直接关闭；Space 切换对比保留在该 sheet | 0 |
| BackgroundProtectionEditor | DeepSkyRecipeSheet | BackgroundProtectionEditor.swift:68 直接绑定 | 取消不提交局部保护编辑；保存仍按原模型规则 | 1：保存；既有 Return 默认操作 |
| SerImportView | WorkspaceToolbar | SerImportView.swift:50 直接绑定 | 查看元数据的 .task 随视图销毁取消；导入先交给 workspace，再关闭 sheet | 1：ser.import |
| XisfExchangeView | WorkspaceToolbar | XisfExchangeView.swift:42 直接绑定 | 转换先交给 workspace，再关闭 sheet；配置页可取消 | 1：xisf.convert |
| CalibrationMasterImportView | CalibrationLibraryView | CalibrationMasterImportView.swift:74 直接绑定 | 显式取消仍启用并调用 session.cancel()/close()；busy 保留 interactiveDismissDisabled | 1：calibration.import-save |
| CalibrationMasterBuildView | CalibrationLibraryView | CalibrationMasterBuildView.swift:23 直接绑定 | 显式关闭调用 model.close()（取消并废弃草稿）；busy 保留交互关闭限制；另有停止按钮 | 1：calibration.build-save；制作按钮为次级 |
| CalibrationConstructionView | CalibrationLibraryView | CalibrationConstructionView.swift:75 直接绑定 | 只读核验 .task 随视图销毁取消；关闭不受 busy 禁用 | 0 |
| CalibrationJobView | CalibrationLibraryView | CalibrationJobView.swift:30 直接绑定 | 显式关闭调用 model.cancel()；busy 阻止交互关闭；已有停止并保留进度入口 | 0–1：无 directory 时 start；否则 taskResult 中 resume，分支互斥 |
| CalibrationMasterReviewView | CalibrationLibraryView | CalibrationMasterReviewView.swift:63 直接绑定 | 保存 busy 时禁用关闭/交互关闭，等待审计记录事务完成 | 1：calibration.review-save |
| CalibrationDeclarationView | CalibrationLibraryView | CalibrationDeclarationView.swift:56 直接绑定 | 写修正副本 busy 时禁用关闭/交互关闭 | 1：calibration.declaration-save |
| CalibrationBatchView | CalibrationLibraryView 与 CalibrationJobView（两个入口） | CalibrationBatchView.swift:76 直接绑定 | busy 时禁用关闭/交互关闭；“停止并保留进度”沿用 model.cancel() | 1：有 directory 时 batch-run，否则 batch-save，互斥 |
| CalibrationQualityView | CalibrationLibraryView | CalibrationQualityView.swift:56 直接绑定 | 检查保存 busy 时禁用关闭/交互关闭 | 1：calibration.quality-run |
| CalibrationStackProjectView | CalibrationJobView | CalibrationStackProjectView.swift:59 直接绑定 | 显式关闭调用 model.cancel()；busy 保留交互关闭限制 | 1：created 后 stack-open，否则 stack-save，互斥 |
| SpectralProfileLibraryView | SpectralCalibrationView | SpectralProfileLibraryView.swift:30 直接绑定 | 显式关闭可用；onDisappear 取消 operation | 1：spcc.library.use |
| SpectralNarrowbandProfileView | SpectralProfileLibraryView | SpectralNarrowbandProfileView.swift:53 直接绑定 | 取消 operation 后关闭；onDisappear 再次取消 | 1：spcc.narrowband.create |
| GaiaCatalogDownloadView | SpectralCalibrationView | 共享 ToolSheetCloseButton | operation 存在时禁用关闭/交互关闭，⌘. 取消；待任务退出后关闭 | 1：gaia.use |

## 结论和阶段边界

- 28 种内容均有显式 Esc 关闭/取消入口；本阶段补齐的是 MaskBrushEditorSheet。无需修改其余关闭业务流程。
- 11 种内容在对应 busy/locked 状态下禁用 Close：WorkflowLibrary、TimeSeries、BackgroundReview、GHS、PlateSolve、SPCC、Gaia、CalibrationMasterReview、CalibrationDeclaration、CalibrationBatch、CalibrationQuality。它们在任务或保存事务结束后可 Esc 关闭；不能报告成“所有状态都可立即 Esc 关闭”。
- CalibrationMasterImport、CalibrationMasterBuild、CalibrationJob、CalibrationStackProject 在 busy 时保留 `interactiveDismissDisabled`，同时保留可用的显式取消/关闭按钮。按钮路径按源码调用既有取消逻辑；实际系统交互关闭与按钮快捷键的分派仍需原生 UI 验证。
- 每种 sheet 在当前显示分支下最多一个 prominent。SPCC 已改为计算/保存条件交接；DeepSkyRecipeSheet 内部导入和质量复查按钮降为次级，底部互斥主操作保留。文件内有多个 prominent 声明不等于同时显示多个。
- 本阶段核对的是“最多一个”。GHS、BackgroundReview、PlateSolve 等仍沿用保存按钮（结果未就绪时禁用）作为唯一 prominent，并未提前实现 Phase 2 ToolSheetShell 的完整“先计算、后保存”交接规则。
- `WorkspaceStorageView` 当前直接嵌在检查器中，不是 sheet；不虚增统计，也不新增关闭按钮。
- 四个 popover 为 AstroDevelopControl、ContinuumToneControl、GreenCastControl、DisplayGridControl；应用按钮均为 `.bordered`。本阶段保留原 popover 呈现，Phase 3 再内嵌到检查器。
- 表格仅评价当前顶层 sheet。嵌套 sheet 显示时，父 sheet 的按钮不应被计为当前 sheet 的主操作。

## 可复核命令

```sh
rg -n '\.sheet\(|\.popover\(' packages/PhotonStackUI/Sources apps/PhotonStackMac/Sources
rg -n 'cancelAction|ToolSheetCloseButton|interactiveDismissDisabled' packages/PhotonStackUI/Sources
rg -n 'borderedProminent|toolPrimaryAction' packages/PhotonStackUI/Sources
```

最终复核构建日志为 `artifacts/ui-redesign-phase1/macos-verification-build.log` 和 `artifacts/ui-redesign-phase1/qa-verification-build.log`。此前 SkyAnnotationCanvas 与 NativeImagePreview 缺少 PhotonStackAppCore 直接导入的警告已修复；这两份日志仅保留既有 EngineCurvePreview 的 `init(cString:)` 弃用警告和 SwiftPM `--build-system native` 弃用提示，没有新增源码警告。ParameterRow 的独立 SwiftUI 类型检查也未产生警告。
