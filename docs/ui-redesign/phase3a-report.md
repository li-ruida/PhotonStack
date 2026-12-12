# Obsidian Darkroom v2 · Phase 3a

## 修改文件

完整的新增、修改、删除清单见 [phase3a-files.md](phase3a-files.md)。本阶段限于 UI、应用命令与隔离 QA；未修改工作区模型、持久化项目结构、Processing、引擎或 CLI。

## 设计决策

- 空项目统一为深空序列、天区拼接、单张母片精修三张等高卡。只有深空导入照片为主操作；打开项目和已有最近项目在卡片下方。空态收起侧栏，隐藏工作流与步骤。系统原生侧栏切换按钮保留，方便恢复导航。
- 主窗口只保留一条原生工具栏：项目菜单、工作流与紧凑步骤、导入、阶段主操作。深空与拼接共用结构；分析/筛片仍先打开筛片工作台，原拼接输入签名缓存和动作语义不变。
- 紧凑工具栏会弱化 SwiftUI 的 prominent 样式，因此阶段主按钮使用小型 AppKit `NSButton` 桥接；系统负责按钮外观、焦点、禁用状态与辅助功能。未把主窗口的 Return 绑定为默认操作，避免抢数值输入提交。
- 文件名、实际显示来源和尺寸放在画布信息胶囊；缩放、来源、对比、叠加、背景移到 HUD。HUD 不占用布局高度；次级菜单为中性色，空闲两秒降到 40%，键盘聚焦、增强对比度或减少透明度时保持清晰。
- 原 ActionBar 删除。比较进 HUD；检查/生成源预览/自动拉伸保留在项目工具菜单；与检查器重复的快速调整菜单删除；撤销与重置暂放检查器固定底栏，Phase 3b 再合并完整调整操作。
- 错误放在固定 StatusBanner；本次会话成功完成的导出显示四秒 Toast，可在 Finder 中显示。打开历史项目不会重播旧导出成功提示。
- 临时对比仅替换显示内容，不改变工作输入或编辑历史。处理刷新保留旧图，HUD 使用已成功显示的来源；跨素材/项目切换会重建画布，防止旧像素挂上新文件名。FITS 曲线预览优先级保留。
- 像素读数使用已经解码的显示 CGImage，明确标为 Display RGB。现有模型没有可复用的原生线性采样接口，因此按规格跳过线性读数，未添加引擎调用。
- Tab/Esc 的专注模式是临时状态，不把检查器暂时隐藏写入持久化偏好。快捷键按当前窗口、文本编辑与附加 sheet 隔离；完整清单见 [phase3a-shortcuts.md](phase3a-shortcuts.md)。

## 验证

- 按要求运行完整 Swift 测试：693 项通过，17 项因真实数据/服务条件跳过；日志 `artifacts/ui-redesign-phase3a/swift-tests-final.log`。既有 `EngineCurvePreview.init(cString:)` 与 native build-system 参数弃用提示保留，没有新增源码警告。
- 默认 GUI 构建的 PhotonStackMac、PhotonStackQualityQA 均通过。只运行独立 QA bundle，未替换或退出生产应用，未写用户设置或原片。
- `git diff --check` 通过。原 identifier 均保留，见下一节。
- 原生交互检查 32 项通过：⌘0/1/+/-、Z、按住 Space/反斜线恢复、双击、拖动平移、专注模式与两侧面板切换、数值输入和真实 GHS sheet 的快捷键隔离；最后恢复曝光数值并确认工作输入 URL 不变。触控板捏合处理函数保留，未伪造物理触控板事件来宣称自动覆盖。
- FITS 曲线集成检查通过：实际 NativePreviewImageView 像素与来源在曲线预览后改变，重置后像素 SHA256 完全恢复；输入、预览 URL、素材和编辑历史不变。测试使用合成 FITS，只证明渲染与非破坏性行为。
- 56 张前后矩阵各自完整；另有三种辅助功能环境、曲线、筛片/GHS Esc、侧栏键盘选择、8 张拼接布局及逐步工作区交互证据。中英、明暗、两种尺寸均检查；review/GHS 截图记录实际 1180×780 sheet，而非声称 sheet 缩成 1120×720。

## Identifier diff

静态扫描基于 Phase 2 的 338 项。`workspace.single-frame-preview` 从 FITS 底栏直接修饰迁入 CanvasHUD 的 `provenanceIdentifier` 参数；`journey.next` 从 SwiftUI Button 直接修饰迁入原生主按钮的 identifier 参数。实际 AX 中仍可找到这两个标识。所有步骤的 `journey.step.*`、`journey.mosaic-step.*`、拼接主动作和原工具入口继续保留。

新增欢迎卡/天区母片/最近项目、主画布、进度、显示像素读数及撤销/重置标识。完整集合与逐项差异见 `artifacts/ui-redesign-phase3a/identifier-diff.json`。

## 截图与量化结果

- 对比索引：`artifacts/ui-redesign-phase3a/index.html`
- 结构化检查：`audit.json`、`verification-summary.json`
- 最终矩阵：`before/`、`after/`；补充组：`accessibility/`、`curves/`、`interaction/`、`mosaic/`、`fits-curve/`、`workspace-interactions/`
- 视觉记录：`visual-review-zh.md`、`visual-review-en.md`；静态记录：`static-review.md`

| 检查 | 结果 |
| --- | --- |
| 同一视图最多一个主操作 | 欢迎页和主工作区各一个；阶段主操作为原生按钮，检查器仍为次级按钮 |
| 1440×900 后期画布 | 806×830 pt；最初 806×624，累计增加 **206 pt**；相比 Phase 2 增加 190 pt |
| 1120×720 后期画布 | 486×650 pt；窗口实际尺寸与请求一致 |
| 中英小窗口 | 步骤、按钮、HUD 完整；文件名与项目标题按设计中间截断；无新增横向滚动 |
| 预览底色 / GroupBox | 使用统一 canvas/matte；唯一 Color.black 是蒙版像素，不是预览底色；GroupBox 继续使用根视图统一卡片样式 |
| Esc | 本阶段受影响的筛片、GHS 入口实测；其它工具延续 Phase 2 的 28 种真实 sheet 关闭/恢复验证，未改其关闭代码 |
| 辅助功能 | HUD/像素/主按钮在 AX 树中保留命名；Toast 使用原生 announcement；三种偏好均在 QA 进程内模拟并断言 SwiftUI 实际读取值 |

## 遗留范围与验证边界

Phase 3b 的检查器重组、导出设置独立 sheet、固定完整调整栏，以及 Phase 3c 的筛片工作台尚属后续子阶段。当前检查器仍是四页和固定 320 pt，这是分阶段交付边界。

未开启系统 VoiceOver 做端到端语音验收，未做物理触控板捏合录制；未宣称合成测试代表真实天文画质。截图使用仓库默认 GUI 构建，与既有打包路径一致；现代 glass-linked native GUI 的合成器截图不在此证据范围内。native 参数用于要求的测试命令。
