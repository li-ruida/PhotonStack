# Obsidian Darkroom v2 — Phase 1

分支：`codex/obsidian-darkroom-v2`。基于已 fetch 的远端性能优化分支 `origin/codex/processing-performance`，基线提交 `56347aa1ab06c36dae556eee8de830ffab6e4808`。本阶段仅做主题、外观设置及视觉/控件改进，保留工作区信息架构。未改 C++、CLI 算法、项目模型或处理配方。

## 修改文件

完整新增/修改路径见 [文件清单](phase1-files.md)。新增内容主要为设计系统、参数行、外观设置测试、隔离 QA 场景驱动及本文档；没有删除源码文件。截图和运行日志按仓库既有规则保留在被忽略的 `artifacts/`，不进入源码提交。

## 设计决策和边界

- 暗房默认，另可选跟随系统/浅色；画布可选近黑、深灰、中灰。设置使用既有串行持久化链路，旧配置缺失字段时采用默认值，不另建竞争保存源。两个新字段单独记录修改次数，保证加载前或加载中“改出再改回”的明确选择不会被旧磁盘值覆盖。WorkspaceModel 的修改仅涉及这些显示设置，不改处理语义。
- 暗画布在浅色外观下仍保持暗色，使用专门的浅色文字；预览背景和图像 matte 不进入像素处理或导出结果。星圈通过真实 NSScrollView 放大倍数计算固定屏幕线宽，保留 1:1 映射。
- 状态文字与图标统一使用主题 success/warning/error，原生筛片表格同步使用动态 NSColor。为满足普通文字 AA，暗色 error 从规格的 `#E5534B` 微调为 `#E6564E`，浅色 success 从 `#187B47` 微调为 `#187A47`；其余语义色不变。按 sRGB 相对亮度计算，这三种语义色在各自暗/浅色 chrome 与 card 上的最低对比度为 **4.54:1**，证据见 `artifacts/ui-redesign-phase1/semantic-contrast.json`。此结论仅覆盖这些不透明主题色组合，未测量全部系统 label、禁用/第三级文字或图像叠加层，不能据此宣称整个界面均已通过 AA。
- 直方图只有亮度 bins，不因曲线选中 RGB 单通道而伪装成通道直方图。GHS 前后直方图用虚线/灰色填充分辨，曲线保持中性。
- 参数行保留原调用 API、精确输入、fractionLength、RTL、连续/松手提交及原生可访问性 Slider。全部 36 处调用提供真实默认值；支持双击重置、⌥ 精调、焦点内方向键和 Shift 大步。常规单行标题时高 36 pt，长标题可增高以避免截断。
- 检查器操作降为次级；主窗口由旅程操作承担唯一 prominent。SPCC 计算与保存按结果有效性互斥交接。科学弹窗完整 ToolSheetShell 迁移与 `.defaultAction` 策略属于 Phase 2；此阶段保留 ⌘Return，避免误触数值输入。
- ⌘H 已正确调用系统隐藏应用，不按过时描述改键。既存 ⌥⌘W 的系统惯例重叠如实列入快捷键表；本阶段未添加全局画布或筛片单键操作。
- 基线窗口的 720 pt 是内容最低高度，导致请求 1120×720 时实际被钳至 1120×772。新版用极小的 AppKit 桥接测量标题栏实际高度，回传 SwiftUI 内容最低高度，避免和原生窗口约束竞争；已实测实际窗口和 minSize 都为 1120×720。
- 无数据时的曲线刷新入口低于控制点命中层级，保留拖动优先级；忙碌科学任务的 Esc 禁用及取消/保存事务规则保持不变。

原生工具栏的中文菜单因 0.5 pt 取整出现截字；为带图标和展开箭头的菜单设置 84 pt 最小点击宽度（英文仍按固有宽度伸展），已在隔离实窗核对。窄窗口的底部操作栏使用原生 icon-only Label，保留语音标签与 help；宽窗口仍显示文字。侧边栏仅抑制 NSTableView 的不透明系统选中背景，保留原生 List 选择/键盘/可访问性，再使用 accentSubtle 行背景。两处装饰桥接均不参与鼠标命中。

现有 `GroupBox` 入口统一应用共享卡片样式；`.quaternary` 和 `.background(.bar)` 使用点已清除。仅剩的 `Color.black` 表示蒙版画笔的遮盖像素，不是预览底色，因此保留。

关闭主窗口、只保留 Settings 后切换浅色和深灰背景，再重开主窗口，模型/CommandState/磁盘三者保持一致，真实隔离窗口验证通过，证据见 `artifacts/ui-redesign-phase1/settings-lifecycle/`。

详见 [快捷键审计](phase1-shortcuts.md) 与 [sheet 审计](phase1-sheet-audit.md)。

## 验证

完整 Swift 测试命令：

```sh
PHOTONSTACK_TEST_CLI="$PWD/build/debug/apps/PhotonStackCLI/photonstack" \
  tools/scripts/test-swift.sh --build-system native
```

本轮重新运行完整套件通过：测试运行器报告 693 项，另记录 17 项按既有数据/服务条件跳过。当前 macOS 主程序和 QA 程序分别通过 native 与项目默认 SwiftPM GUI 构建。默认 GUI 构建没有警告；native 构建只有既有 `EngineCurvePreview.init(cString:)` 和 `--build-system native` 弃用提示，没有新增源码警告。日志：`artifacts/ui-redesign-phase1/swift-tests-final-verification.log`、`macos-verification-build.log`、`qa-verification-build.log`、`macos-default-build.log`、`qa-default-build.log`。新增覆盖旧配置兼容、外观/背景 round-trip、异步加载合并、项目内容不变、颜色解析、参数精调与边界，以及 1×/2× 像素密度下的真实星圈渲染。旧 `max(0.1)` 实现的反例在 5% 缩放出现约 0.502 pt 线宽并触发 10 项断言失败；新版为约 0.995–1.003 pt。见 `star-overlay-render-regression.json`。

## Identifier diff

基线 335 个静态字串/插值模板，新版 339 个，删除 0、新增 4。保留所有 rawValue 和现有入口；新增 `settings.appearance`、`settings.canvasBackground`、`settings.about`、`workspace.canvas-background`。最终清单存于 artifacts。动态拼接的 `finish.tab.` 和旅程模板单独保留并由真实 UI 场景驱动验证。

## 截图与尺寸

统一放置在 `artifacts/ui-redesign-phase1/before/`、`after/`，JSON 记录请求窗口、实际窗口、内容和原生图像 viewport 的 pt 尺寸，PNG 使用真实隔离 QA 窗口渲染。所有输入为确定性合成图或 FITS，不作为天文画质验收。未启动、替换生产 App，未使用生产设置或校准库。

前后各 56 张，覆盖中文/英文 × 暗房/浅色 × 两种主窗口尺寸 × 七种场景。另有曲线页 2 张、辅助显示模式 3 张。在最后一次布局修正后重新构建，并用同一隔离 QA 二进制全量重拍新版矩阵及补充场景。此前的工具栏菜单截断、浅色筛片菜单标题缺失、暗画布说明对比度，以及空曲线提示与中心控制点重叠已修正；最终 56 张主场景已逐图检查；`audit.json` 对前后及补充的 120 张图片验证通过，所有新版图片来自同一二进制。构建溯源见各目录 `build-provenance.json`，源码指纹见 `source-manifest.json`。

| 场景 | 基线 | Phase 1 | 说明 |
| --- | --- | --- | --- |
| 1440×900 后期基础页画布 | 806×624 pt | 806×640 pt | 同一窗口大小，高度增加 16 pt |
| 请求 1120×720 的主窗口 | 实际 1120×772 pt | 实际 1120×720 pt | 旧版以内容高度限制，新版为实际整窗尺寸 |
| 上述小窗口的画布 | 486×496 pt | 486×460 pt | 实际整窗高度不同，不能当作同尺寸画布回退 |
| 筛片弹窗 | 1180×820 pt | 1180×820 pt | 保留既有尺寸；文件名中的尺寸指父主窗口 |
| GHS 弹窗 | 1100×780 pt | 1100×780 pt | 同上；统一可缩放 shell 留到 Phase 2 |

辅助显示验证仅在隔离 QA 进程模拟 NSWorkspace 对应开关，没有写系统偏好。分别断言真实 SwiftUI 环境读取到增强对比度、减少透明度、减少动态效果；增强对比度还记录到 `NSAppearanceNameAccessibilityDarkAqua`。这些证据不等于更改过系统设置，也未执行完整 VoiceOver 播报验收。

GHS 与深空筛片弹窗已实际发送只面向 QA PID 的 Esc，断言 attached sheet 消失。原生侧边栏通过 AX 选中第二张，再按 ↓ 切到第三张，核对了模型的实际选择。其余 sheet 的 Esc 为源码控制流审计，忙碌任务的关闭限制保持原样。


### 构建与截图边界

截图采用与 `tools/scripts/build-macos.sh` / `package-macos.sh` 相同的默认 SwiftPM GUI 构建。本机默认构建产物记录的 linked SDK 为 14.0；native 构建则为 27.2，会启用不同的系统控件材质。native 产物的 `NSView.cacheDisplay` 曾出现侧栏白块，与 CUA 观察到的真实窗口不符，因此该轮图片不作为验收证据，保留在 `superseded-captures/` 便于追查。最终 `after/` 和补充目录全部使用默认 GUI 构建，不能将这组图片当作 native 新材质界面的视觉验收。

截图前重新激活 QA 窗口，记录并断言 app active / window key，避免非激活灰色被误认为禁用。截图脚本新增二进制 SHA256 和 linked SDK 溯源；续拍或子集重拍不能混入不同二进制，无溯源的旧图片也必须换新目录。未改变系统外观、辅助功能权限或生产应用。

### 逐项量化检查

| 验收项 | Phase 1 结果 |
| --- | --- |
| 同一视图最多一个 prominent | 源码分支审计通过，检查器操作降级，旅程主操作保留；科学工具完整主按钮交接留到 Phase 2 |
| 画布高度增长 | 1440×900 下 624 → 640 pt，增加 16 pt；至少 120 pt 的目标属于 Phase 3a，尚未达到 |
| 1120×720 中英文布局 | 主窗口按实际整窗尺寸截图，文字/按钮适配；文件名允许中间省略。科学 sheet 保留更大的既有尺寸，不宣称能缩到 1120×720 |
| 预览黑底和裸 GroupBox | 预览 `Color.black` 为 0；剩余 1 处为蒙版像素语义。4 处 GroupBox 全部由共享卡片样式接管，未删除容器；`.quaternary` 和 `.background(.bar)` 为 0 |
| Esc 关闭 | 28 种 sheet 内容均有绑定；GHS/筛片实际验证通过。11 种工具在忙碌时继续限制关闭，其他工具为源码审计 |
| 快捷键冲突 | 新增参数行按键限定焦点，新增 Esc 限定 sheet；⌘H 正确保留系统隐藏。既有 ⌥⌘W 重叠如实保留，详见快捷键表 |
| VoiceOver | 参数行提供原生 Slider 可访问性及重置动作；未做完整语音播报验收。HUD/指标列/Toast 属于后续阶段，尚未实现 |
| 辅助显示截图 | 增强对比度/减少透明度/减少动态效果各 1 张，隔离进程模拟并断言真实 SwiftUI 环境值，不等同于系统级全流程验收 |

## 遗留问题

- 完整 VoiceOver 播报、全部科学 sheet 的逐个实际 Esc/忙碌状态验证，以及工具统一布局留到后续阶段。
- 原有 ⌥⌘W 与系统 Close All 惯例重叠尚未更改；英文错误场景原有单数计数仍显示 `1 lights`。
- native SDK 27.2 的现代材质需要窗口合成截图验证；本阶段视觉验收覆盖项目默认 GUI 打包路径。

## 后续阶段

Phase 2 的六组件及全量科学 sheet 统一、Phase 3 的导航/HUD/检查器/筛片重排尚未实施；画布增加至少 120 pt 的指标属于 Phase 3a。本阶段按照用户要求停在视觉方向确认点。
