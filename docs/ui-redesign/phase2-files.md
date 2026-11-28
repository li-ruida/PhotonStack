# Phase 2 文件清单

基线：Phase 1 提交 `d98e3f0`。排除 Python 缓存、临时日志、截图及 artifacts。

合计：**14 个新增、36 个修改、0 个删除**。

## 新增文件

- `docs/ui-redesign/phase2-files.md`
- `docs/ui-redesign/phase2-report.md`
- `docs/ui-redesign/phase2-sheet-audit.md`
- `packages/PhotonStackUI/Sources/DesignSystem/CanvasHUD.swift`
- `packages/PhotonStackUI/Sources/DesignSystem/InspectorSection.swift`
- `packages/PhotonStackUI/Sources/DesignSystem/MetricRow.swift`
- `packages/PhotonStackUI/Sources/DesignSystem/StatusBanner.swift`
- `packages/PhotonStackUI/Sources/DesignSystem/ToolSheetShell.swift`
- `packages/PhotonStackUI/Sources/QA/PhotonStackSheetQAHarness.swift`
- `packages/PhotonStackUI/Sources/QA/SheetQAFixture.swift`
- `tools/PhotonStackQualityQA/QASheetLifecycle.swift`
- `tools/scripts/qa/ui_sheet_audit.py`
- `tools/scripts/qa/ui_sheet_lifecycle.swift`
- `tools/scripts/qa/ui_sheet_matrix.py`

## 修改文件

- `packages/PhotonStackUI/Sources/BackgroundProtectionEditor.swift`
- `packages/PhotonStackUI/Sources/BackgroundReviewView.swift`
- `packages/PhotonStackUI/Sources/CalibrationBatchView.swift`
- `packages/PhotonStackUI/Sources/CalibrationConstructionView.swift`
- `packages/PhotonStackUI/Sources/CalibrationDeclarationView.swift`
- `packages/PhotonStackUI/Sources/CalibrationJobView.swift`
- `packages/PhotonStackUI/Sources/CalibrationLibraryView.swift`
- `packages/PhotonStackUI/Sources/CalibrationMasterBuildView.swift`
- `packages/PhotonStackUI/Sources/CalibrationMasterImportView.swift`
- `packages/PhotonStackUI/Sources/CalibrationMasterReviewView.swift`
- `packages/PhotonStackUI/Sources/CalibrationQualityView.swift`
- `packages/PhotonStackUI/Sources/CalibrationStackProjectView.swift`
- `packages/PhotonStackUI/Sources/DeepSkyControl.swift`
- `packages/PhotonStackUI/Sources/GaiaCatalogDownloadView.swift`
- `packages/PhotonStackUI/Sources/GeneralizedStretchView.swift`
- `packages/PhotonStackUI/Sources/MaskBrushEditor.swift`
- `packages/PhotonStackUI/Sources/MosaicSeamReportView.swift`
- `packages/PhotonStackUI/Sources/PlateSolveView.swift`
- `packages/PhotonStackUI/Sources/ResultComparisonView.swift`
- `packages/PhotonStackUI/Sources/SerImportView.swift`
- `packages/PhotonStackUI/Sources/SkyAnnotationView.swift`
- `packages/PhotonStackUI/Sources/SpectralCalibrationView.swift`
- `packages/PhotonStackUI/Sources/SpectralNarrowbandProfileView.swift`
- `packages/PhotonStackUI/Sources/SpectralProfileLibraryView.swift`
- `packages/PhotonStackUI/Sources/TimeSeriesView.swift`
- `packages/PhotonStackUI/Sources/ToolSheetControls.swift`
- `packages/PhotonStackUI/Sources/WorkflowLibrarySheet.swift`
- `packages/PhotonStackUI/Sources/WorkspaceInspector.swift`
- `packages/PhotonStackUI/Sources/WorkspaceProjectInspector.swift`
- `packages/PhotonStackUI/Sources/WorkspaceStorageView.swift`
- `packages/PhotonStackUI/Sources/XisfExchangeView.swift`
- `tools/PhotonStackQualityQA/QAAutomation.swift`
- `tools/PhotonStackQualityQA/QAConfiguration.swift`
- `tools/PhotonStackQualityQA/QualityQAApp.swift`
- `tools/scripts/qa/ui_screenshot_audit.py`
- `tools/scripts/qa/ui_screenshot_index.py`

## 删除文件

无。

生产入口覆盖 28 种 sheet 内容、29 个呈现入口；DEBUG QA 宿主另外提供一个测试入口。WorkspaceInspector 只抽出原折叠测高容器，本阶段没有实施 Phase 3 的检查器信息架构。
