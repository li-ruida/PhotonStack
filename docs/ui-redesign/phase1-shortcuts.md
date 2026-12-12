# Phase 1 快捷键审计

审计范围：`packages/PhotonStackUI/Sources/` 与 `apps/PhotonStackMac/Sources/`。2026-11-28，Phase 1 工作树。检查的是源码中的快捷键和焦点门控，不代替运行时菜单、VoiceOver 和键盘实测。当前有 50 处 `keyboardShortcut` 声明，另有参数滑轨的局部 `onKeyPress`。

## 当前应用及工作区快捷键

| 快捷键 | 操作 | 声明位置 | 范围/说明 |
| --- | --- | --- | --- |
| ⌘, | 设置 | `PhotonStackApplicationCommands.swift` | 应用菜单，`openSettings()` |
| ⌘H | 隐藏 PhotonStack | 同上 | 正确调用 `NSApp.hide(nil)`；附件所称“覆盖隐藏应用”不符合当前源码，不改键 |
| ⌥⌘H | 隐藏其他应用 | 同上 | 正确调用 `NSApp.hideOtherApplications(nil)` |
| ⌘Q | 退出 | 同上 | 保留现有未保存/运行任务退出确认语义 |
| ⌘N | 新建项目 | `WorkspaceToolbar.swift` | 原入口及禁用条件保留 |
| ⌘I / ⇧⌘I | 导入文件 / 文件夹 | 同上 | 导入菜单 |
| ⌥⌘W | 工作流库 | 同上 | 既存绑定；与 macOS 的“全部关闭”惯用键重叠，见下方限制 |
| ⌥⌘C | 校准库 | 同上 | 已占用；不能把它再次分配给日志 |
| ⌘O / ⌘S | 打开 / 保存项目 | 同上 | 项目菜单 |
| ⇧⌘D | 深空处理 | `PhotonStackApplicationCommandState.swift` | Process 菜单，原通知及可用条件保留 |
| ⇧⌘R | 批量配准 | 同上 | 与筛片 ⌘R 不同 |
| ⇧⌘L | 预览图层堆栈 | 同上 | 与拟议日志 ⌥⌘L 不同 |
| ⇧⌘M | 导出产品清单 | 同上 | 原通知及可用条件保留 |
| ⌘Z / ⇧⌘Z | 编辑图撤销 / 重做 | `WorkspaceEditGraph.swift` | 原视图级绑定；Phase 1 未改变文本框响应链 |
| ⌘K / ⌘R | 筛片保留 / 排除 | `DeepSkyReviewView.swift` | 保留现有选择和可用条件 |
| ⌥↑ / ⌥↓ | 上一帧 / 下一帧 | `DeepSkyReviewFrameDetail.swift` | 不与参数行新增 ↑↓ 冲突 |
| Space | 切换对比成片 | `ResultComparisonView.swift` | 仅该 sheet 当前存在显式绑定 |

## 弹窗和参数控件

| 快捷键/手势 | 操作 | 范围/说明 |
| --- | --- | --- |
| Esc (`.cancelAction`) | 关闭/取消当前 sheet | 28 种 sheet 内容都声明了关闭入口，直接绑定或通过 `ToolSheetCloseButton`；忙碌状态规则见 sheet 审计表。Phase 1 仅补齐 MaskBrushEditorSheet 的缺失绑定 |
| ⌘. | 取消工具任务 | `ToolTaskStatus` 及 Gaia 下载；仅在取消回调存在时提供。保存事务可能不提供取消 |
| ⌘Return | 工具主操作 | `toolPrimaryAction(when:)`；SPCC 的计算与保存按有效结果状态交接，同一时刻只有一个接收此键 |
| Return (`.defaultAction`) | 新建项目 / 保存背景保护蒙版 | `NewProjectSheet`、`BackgroundProtectionEditor` 的既存绑定 |
| ↑ / ↓ | 参数增减一个小步 | 仅 ParameterRow 滑轨取得焦点时处理；每步为范围的 1% |
| ⇧↑ / ⇧↓ | 参数增减一个大步 | 仅滑轨焦点；小步的 10 倍 |
| ← / →、⇧← / ⇧→ | 参数水平步进 | 保留左右键，并尊重 RTL 方向；Shift 使用大步 |
| ⌥ 拖动 | 1/10 精调 | 只在当前拖动回调读取修饰键；按下或松开 ⌥ 时重设锚点，避免数值跳变；不安装全局事件监听 |
| 双击标签或旋钮 | 恢复真实默认值 | 使用每个调用显式传入的 `resetValue`，无推断范围下界；重置也提供原生可访问性动作 |

参数行只消费无修饰或 Shift 的箭头；遇到 ⌘、⌃、⌥ 会返回 `.ignored`。数值框保留 SwiftUI `TextField` 的精确输入与 `fractionLength`，不把 Return 全局重定义为执行科学操作。所有新增参数交互有中英文 `.help()`；Phase 1 未增添全局画布/筛片键。

## 冲突结论与阶段边界

- 本阶段新增 Esc 位于当前 sheet，参数方向键位于已聚焦滑轨；没有新增全局按键重用。
- ⌘H 是正确的系统隐藏命令，不存在附件描述的误用。
- ⌥⌘C 已分配校准库。拟议日志键 ⌥⌘L 在当前源码中没有绑定，保留给后续阶段。
- Space 已用于对比 sheet。后续“按住临时 1:1”必须限定画布焦点，不能添加窗口范围的 `.keyboardShortcut(.space)`。
- 既存 ⌥⌘W 用于工作流库，而 `PhotonStackMenuBarCoordinator` 保留并翻译原生 Close All 项；其运行时优先级须实测。Phase 1 没有改动此既存绑定，不能宣称全部既有快捷键都已证明与系统无冲突。
- 拟议 ⌘0、⌘1、⌘+/⌘−、Z、反斜线、⌃⌘S、⌥⌘I、Tab 专注模式及 P/X/U 单键筛片尚未实施；属于后续交互阶段。原生表格的系统导航不等同于新增的单键筛片命令。
- 科学 sheet 继续使用 ⌘Return；统一 ToolSheetShell 的 `.defaultAction` 策略留给 Phase 2，并须验证数值框提交不会误执行。

## 参数默认值和检查范围

静态扫描确认 36 个 `ParameterSlider` 调用均包含显式 `resetValue` 和本地化 `resetLabel`。AstroDevelop 的单个 wrapper 调用另覆盖 10 个参数，均从 `AstroDevelopSettings()` 对应字段取得默认值。`ParameterSlider` 是 `ParameterRow` 的兼容 typealias；原 identifier 的所在调用保留。

四项新增行为测试覆盖高精度/非有限数值、超出滑轨后返回无回差、⌥ 精调及中途切换无跳变、Shift 步进与固定范围。独立 SwiftUI 类型检查没有控件警告；最终包测试结果由主报告记录。

`tools/scripts/qa/` 中既有脚本为算法、CLI、数值和性能验证，检索没有 UI accessibility identifier 引用。本轮新增 `ui_screenshot_matrix.py` 通过 QA 场景参数运行独立 app，QA 驱动通过原有 identifier 及原生 AXPress 实际导航，完整矩阵结果见主报告。纯样式/布局改动不改变既有算法脚本接口，不宣称已重跑全部算法验证。
