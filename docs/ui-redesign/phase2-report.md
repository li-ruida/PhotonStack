# Obsidian Darkroom v2 — Phase 2

分支：`codex/obsidian-darkroom-v2`；阶段基线：`d98e3f0`。本阶段统一基础组件与完整科学/管理弹窗，主窗口导航和信息架构留在 Phase 3。没有修改 C++、CLI、项目持久化模型或处理任务语义。

## 修改文件

完整路径按新增/修改/删除分组见 [文件清单](phase2-files.md)。源码变化集中于 `DesignSystem/`、28 种 sheet、存储错误显示，以及仅在 DEBUG QA App 使用的真实弹窗测试入口。

## 设计决策

- `ToolSheetShell` 提供 compact 560×420、standard 880×620、review 1180×780 默认尺寸，允许拖动缩放；以每工具 id 在 `@SceneStorage` 保存当前场景的宽高。最小尺寸分别为 560×420、800×540、980×640，避免参数或原生列表挤压。图像工具采用左预览、右 320 pt 可滚动参数；校准库、报告等非图像工具保留适合其内容的列表/表格。
- 标题、关闭和源/配方选择一致；错误、进度与操作固定在 footer。当前有效结果出现后，计算退为次级，由保存/使用或查看已保存结果接管 Return 主操作。测光、质量检查等原本一次完成计算与写盘的事务不拆开，完成后突出查看结果。
- `InspectorSection` 复用原测高折叠动画，以 section id 保存展开状态。`ParameterRow` 保留 Phase 1 行为及四组 Preview。CanvasHUD、MetricBadge/MetricRow、Toast 已完成独立组件；主画布/筛片实际接入属于 Phase 3。
- `StatusBanner` 提供状态图标、关闭、详情与错误完整复制。长错误仅用首行做摘要，完整文本保留在可滚动详情和复制结果中。关闭只隐藏当前提示，不改业务错误或保存有效性。
- 使用小型 AppKit 窗口桥接补齐 SwiftUI macOS 14 的 sheet 尺寸恢复接口；它只接触自身 attached sheet，不替换窗口 delegate。已修复视图先进入窗口、之后才开始 sheet 时遗漏初始化的时序。
- `ToolSheetCloseButton` 继续保留各工具原先的 busy 限制。事务保存期间关闭仍被禁用；原本允许关闭并取消任务的工具仍通过其原取消路径。完整表见 [sheet 审计](phase2-sheet-audit.md)。
- 键盘变化：当前唯一主按钮由 ⌘Return 改为 Return (`.defaultAction`)；Esc 与原取消任务 ⌘. 保留。原生数字 TextField 的 Return 提交先于默认按钮，已用真实窗口验证。主窗口新增快捷键与焦点作用域留到 Phase 3。

## 测试结果

最终完整 Swift 命令：

```sh
PHOTONSTACK_TEST_CLI="$PWD/build/debug/apps/PhotonStackCLI/photonstack" \
  tools/scripts/test-swift.sh --build-system native
```

完整套件通过；测试运行器报告 **693 项，17 项按既有数据/服务条件跳过**，执行 79.740 秒。仅原有 `EngineCurvePreview.init(cString:)` 与 `--build-system native` 弃用提示，无新增源码警告。主程序与隔离 QA 程序的默认 SwiftPM GUI 构建均成功、零警告。日志：`artifacts/ui-redesign-phase2/swift-tests-final.log`、`macos-build.log`、`qa-build.log`。`git diff --check` 通过。

全部 **28 种真实 sheet** 在英文暗色 fixture 下验证：打开 → 精确最小尺寸 → 真实鼠标拖动 → Esc → 按实际尺寸重开 → 再次 Esc。112 张图片通过独立几何、外观、原生窗口和构建校验。没有把忙碌事务强行中断当作 Esc 验收；原忙碌约束另由源码审计保留。

`component-probes/` 的原生探针覆盖：早/晚 sheet 挂载、窗口 resize 回调与清理、真实 SwiftUI sheet 关闭重开、数字框 Return 提交、HUD 透明区域原生命中及两秒 idle、Toast 替换/销毁取消及四秒单次自动关闭。对照旧实时 ideal 尺寸能复现布局反馈，新实现固定 layout ideal，仅通过 bridge 恢复记录值。真实拖动后的内容增量可能与指针增量不同，因此生命周期验证记录实际原生尺寸并严格用该尺寸检查重开；不把指针位移当作窗口尺寸契约。

## Identifier diff

原始 `accessibilityIdentifier("…")` 静态扫描 339 → 338，3 项变更为参数传递，实际契约保留：

| 旧标识符 | 新承载位置 |
| --- | --- |
| `calibration.job-close` | CalibrationJobView → ToolSheetShell `closeIdentifier` |
| `calibration.stack-close` | CalibrationStackProjectView → ToolSheetShell `closeIdentifier` |
| `calibration.job-error-details` | CalibrationJobView → StatusBanner `detailsIdentifier` |

新增 2 个 DEBUG QA 宿主标识符；shell 同时按工具 id 生成新的关闭标识符。原动态插值及 helper 参数传递契约保留。原始扫描清单在 `artifacts/ui-redesign-phase2/identifiers-{before,after,removed,added}.txt`；不把参数迁移误称为功能入口删除。真实标识符分派由最终弹窗运行验证补充。

## 截图路径与实测

- [主场景前后对比](../../artifacts/ui-redesign-phase2/index.html)：前后各 56 张，覆盖中文/English × 暗房/浅色 × 1120×720/1440×900 × 七种场景。
- [完整弹窗生命周期](../../artifacts/ui-redesign-phase2/sheet-lifecycle/index.html)：28 种 × 默认/最小/拖动后/重开，共 112 张。
- `accessibility/`：GHS 增强对比度、减少透明度、减少动态效果各一张，隔离进程模拟并校验实际 SwiftUI 环境。
- `curves/`：中文暗房和英文浅色最小尺寸各一张；`interaction/`：实际 GHS/筛片 Esc 与侧栏键盘选择各一张。
- 主矩阵及补充 **120 张校验通过**；加上弹窗生命周期共 **232 张**。新版与补充、弹窗生命周期均来自同一最终 QA 二进制，SHA256 和 linked SDK 记录在各目录 `build-provenance.json`；源码指纹为 `source-manifest.json`。之前调查和修复前图片位于 `superseded-captures/` 或 `sheet-probe-*`，不计为最终验收。

| 量化项 | Phase 2 结果 |
| --- | --- |
| 同时 prominent | 28 种 sheet 分支逐项审计，当前有效结果和计算条件互斥；完整动作表见 sheet 审计 |
| 1440×900 后期画布 | 中英、深浅色均 **806×640 pt**，相对 Phase 1 的 806×640 增量 **0 pt**；相对原始 806×624 累计 +16 pt。至少 +120 pt 留 Phase 3a |
| 最小布局 | 主场景覆盖实际 1120×720；全部 sheet 另调整到其 compact/standard/review 最小尺寸，英文暗色逐图检查。较大的 review 默认尺寸不冒称 1120×720 |
| Color.black / GroupBox | 预览继续采用 canvas/matte；唯一 Color.black 为蒙版遮盖像素。GroupBox 通过共享卡片样式呈现 |
| Esc | 28 种空闲 fixture 实测两次关闭；GHS/筛片另通过真实工作区入口验证；忙碌限制按原事务保留 |
| 键盘 | 唯一主操作 Return、关闭 Esc、原取消任务 ⌘.；数字编辑 Return 实测；新主窗口快捷键留 Phase 3 |
| 可访问性 | 新组件具原生标签、值与 Toast 公告；完整 HUD/指标接线和播报验收留 Phase 3，不将属性声明等同于完整 VoiceOver 实测 |
| 辅助显示 | 三种模式截图与 SwiftUI 环境断言通过，未改系统辅助功能偏好 |

最终视觉检查修复 Gaia 的失败后读取提示、星等标签和错误摘要，并移除比较窗重复错误说明。最小尺寸内的拼接审计表可正常向下滚动查看全部数据，未删减证据。所有输入都是确定性合成图/FITS；校准与响应库 fixture 使用真实 CLI 生成记录，但这组图片不作为真实深空图像质量验收。

## 遗留问题与阶段边界

- WorkspaceStorage 的错误已明确呈现为可复制/关闭的 banner，目前仍随检查器父级滚动；主窗口固定状态区域由 Phase 3 重排完成。
- CanvasHUD、MetricBadge/MetricRow、Toast 的组件已实现；主画布/筛片工作台的全面接入属于 Phase 3。
- 外部求解器、Gaia 网络与所有科学工具成功/忙碌事务状态未被 UI fixture 全覆盖。原片保护、计算和保存语义由原实现与全套回归测试保持。
- 同进程关闭重开证明尺寸记忆，不能单独证明跨应用重启的 SceneStorage 恢复；完整 VoiceOver 播报与真实触控板交互仍待后续验收。
- 图片使用与项目打包路径一致的默认 GUI 构建（linked SDK 14.0）。不把这些 NSView 截图作为 native SDK 27.2 现代材质构建的视觉验收。

生产 App、生产设置和原片未被替换或修改。Phase 2 单独提交后直接继续 Phase 3，无需再次视觉审批。
