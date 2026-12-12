# Obsidian Darkroom v2 · Phase 3c

实现与验收完成。主题、工作台、指标与证据、键盘审片及原生弹出界面均已验证；最终图像复核发现的拼接英文裁切和预检内容高度不足也已修复并重验。

## 修改文件

新增 10 项、修改 13 项、删除 0 项，共 23 项，详见 [phase3c-files.md](phase3c-files.md)。其中 20 项代码、3 项文档；变更限于 UI 展示/输入、UI 测试、隔离 QA 和文档，包含 `WorkspaceLayoutControls.swift` 的审片命令菜单及独立截图归一化 helper。未修改 AppCore、Processing、引擎、CLI、工作区模型或项目持久化格式。

## 设计决策

- 筛片 sheet 顶部为审片/参数分段控件、堆栈模式 popover、预检 popover；搜索、筛选、排序组成第二行。原运行、结果复查、错误、无分析报告和保护编辑分支保留，不改变配方计算或任务语义。
- 使用原生 NSTableView，列为素材、FWHM、偏心率、噪声。指标右对齐、等宽数字，完整数值、单位、路径及警告保留在辅助功能/帮助信息；表头可正反排序，与排序菜单同步。缺失值显示破折号，数值相同时按原采集顺序稳定排序。
- 指标颜色和图标只引用报告已经记录的证据代码，不用当前设置重新计算旧报告的阈值。`DeepSkyReviewFocus` 保持原实现；表格内容与路径选择仍原子更新，程序设置排序描述符时不反向触发用户排序回调。
- 素材列的行容器显式暴露为原生 AXStaticText，保留 `review.frame.<index>`，完整编号、文件名、决定和路径帮助，并隐藏重复子元素的辅助功能节点。首次 GUI 发现仅设置 identifier 的包装容器会被外部 AX 树省略；修正后外部驱动已能定位行，后续选择和排序探针也已执行。
- 原生鼠标 tracking 期间，焦点刷新可能早于最终选择回调。`review-probe-3/driver.log:27–31` 证实点击命中第 3 行、原生已选 `[3]`，随后同路径、无重绘的旧 SwiftUI 选择 `[0]` 将其覆盖。Coordinator 现在仅在模型选择、路径或重绘发生变化时回写；新增回归覆盖未回传的原生选择、显式模型导航、重排和清空。临时诊断代码全部移除，原日志保留。
- ⌘K/⌘R 曾激活保留了初次 `chosen` 数组的 SwiftUI 按钮闭包，导致当前选中第 1 张却修改初始参考帧。保留、排除、恢复自动和原生单键现统一调用 `performCommand`，在激活时读取当前 `presentation` 与 `focus`。既有快捷键、ID、禁用原因、当前报告/忙碌/可用性及撤销保护保持；最终中英真实 ⌘K/⌘R 与 P/X/U、撤销均通过。
- 左侧列表为 400 / 420 / 460 pt 最小/理想/最大宽度，底部固定已选数量及保留、排除、恢复自动、撤销。标记沿用现有 override 事务、当前报告和忙碌保护、20 条撤销上限。成功标记显示四秒 Toast 与撤销入口，每次使用新 UUID；过滤掉最后一张已选素材后也可撤销。
- 右侧顺序改为图像、六项 MetricBadge、决定、剔除依据、观测和测量详情。图像 HUD 提供适应、1:1、2×、按住参考帧。六项为 FWHM、偏心率、噪声、覆盖率、星点数、匹配数，保留历史值含义、原精度和历史星点 ≥ 表示。
- `review-probe-6` 外部 AX 读取发现六项指标是 AXUnknown，已有 label/value 修饰符未提供可读取的 AXValue。MetricRow 与 MetricBadge 各补一个 `.isStaticText` trait，保留现有完整值、单位、状态、ID 和视觉布局；冻结构建的中英六项外部节点均为 AXStaticText，AXValue 读取成功且与报告值、单位匹配；没有用内部标签文本代替外部数值验证。
- 预览父容器使用 `.accessibilityElement(children: .contain)` 后再设置 `review.preview`，避免父 identifier 在外部 AX 树覆盖全部 HUD 子控件的独立 ID；保留缩放和参考按钮语义，最终原生驱动已通过 HUD 缩放和参考按钮 AX 切换。
- 依据、观测、测量折叠时仍显示条数；展开后原 title/detail 文本可选择且不截断。原生高斯样本/历史宽度说明、正负时间残差、拒绝像素数量全部保留。参考帧失败不遮住有效当前图像；原始帧错误仍可在 Finder 定位。
- 按住参考帧由极小原生按钮处理鼠标和聚焦后的 Space；辅助功能 Press 提供切换。它只改变局部显示，不修改输入、决定、编辑图或配准结果。松开、Esc、失焦、隐藏、禁用、换帧、窗口/应用失活、嵌套 sheet 和销毁都会释放。
- 审片页在参数页选中时保持挂载，保存选择和撤销状态，但禁用交互并清除焦点。切换页签前先清原生 first responder；参考按钮还合并父级 isEnabled。系统通知立即释放原生按住状态，绑定发布延至下一轮并校验 generation，延续 Phase 3b 已定位的焦点处理顺序。
- P/X/U/左右方向只由当前 key window 中实际聚焦的原生表格接收，不安装全局事件监听，不注册全应用单键快捷键。原 ⌘K/⌘R 保留。显示菜单的“筛片”子菜单提供保留、排除、恢复自动、撤销与前后帧，并在标题提示按键；执行时重新检查真实表格焦点，不重复绑定快捷键。完整作用域见 [phase3c-shortcuts.md](phase3c-shortcuts.md)。
- 预检关闭时不生成配方或读取头信息。打开沿用 350 ms 防抖及可取消检查；完成快照可复用，显式刷新或相关项目/素材/设置/override/目标路径改变时失效。关闭取消未完成工作，徽标明确是上次检查快照，未检查不显示成功。完整问题、路径、容量和资源估算保留在 popover，方法说明默认折叠。
- popover 不一定成为 key window。`review-probe-5` 证实堆栈模式打开时 key window 仍是筛片 sheet，Esc 原本直接关闭整个 sheet。两种 popover 内容现提供 `onExitCommand`；独立背景 anchor 仅在浮层打开时监听该 presenting window 的无修饰 Esc，关闭当前浮层并消费事件，关闭/移窗/销毁即移除监听。未改全局 sheet 取消逻辑；最终中英验证均先关闭浮层且保留 attached sheet，最后单独 Esc 关闭筛片。

- 最终图片复核发现英文拼接配准分段控件超过检查器宽度，右侧 FITS WCS 与标签被裁切。配准行改用单个原生菜单及可见标签，保留原 binding、完整选项名称、tags 和 `mosaic.alignment`；原生自然高度也消除异常竖向空白。
- 预检浮层初始加载文本很短，只有最大高度的 ScrollView 会在检查完成后仍保留过小视口。内容区现固定为 240 pt 可滚动高度，四项统计、完成计数和方法入口位于问题列表之前；新增独立 AX 标识，四项数值及完成计数严格验证实际滚动视口包含关系，方法说明验证真实展开/收起并逐图检查。预检请求、取消和缓存语义保持。
- 测量依据的 GUI 验收改为先读取真实展开状态，再按需要展开，用真实滚轮把报告对应的记录移入可见区，验证全部文本矩形不超出滚动视口后截图。此前盲目按按钮可能关闭已经恢复的展开状态，旧候选该截图不能证明长依据可见。

## 测试结果

### 已完成的源码与构建检查

- 已完成合并后的 `git diff --check` 和全仓标识扫描。`DeepSkyReviewFocus`、预览 store 前缀逐字节不变；配方及运行函数尾段除页签切换经 `selectTab` 先释放焦点外不变。当前 20 个代码文件的范围及 SHA256 记录于 `source-audit.json`；应用与 QA 观察器保持冻结，外部审片驱动的严格尺寸检查已通过。截图 prime helper 的最终源码哈希也已刷新，补偿 AXSize 的默认尺寸 setup 与审片驱动的真实拖动验证分别记录，不混作同一证据。
- 最终冻结源码完整 Swift 测试 **runner 报告 701 项、17 项条件跳过、0 失败，86.036 秒**。`swift-tests-final.log` 只含既有 `EngineCurvePreview.init(cString:)` 和 native build-system 参数弃用提示。默认 PhotonStackMac / PhotonStackQualityQA 构建分别为 **1.07 / 5.90 秒**，无 warning/error。
- 顶部/列表的 Swift 6 局部类型检查与 parse 通过；最终完整套件执行四项新增回归：单键修饰符隔离、原生表头/程序排序回调、指标稳定排序，以及焦点刷新保留尚未回传的原生选择。
- 合并前使用实际暂存键枚举、排序和证据源码链接既有 AppCore 对象执行两个非 GUI 回归：单键/修饰键路由，以及指标排序方向、稳定同值顺序、计数和决定不变，均通过。合并后的完整套件也已执行新增原生表头、键路由和稳定排序测试。
- 详情/预览/原生参考按钮的 parse 和 Swift 6 局部类型检查通过。预览 store 与原实现逐字节一致；原 identifier 已逐项核对。
- QA 原生驱动独立 `swiftc -warnings-as-errors`、Python AST、观察器对公共 UI 模块的局部类型检查、QAAutomation parse 通过。观察器只读取实际报告、原生表格、像素哈希与模型状态，不注入状态。
- popover 可能既不是 key window，也不在 attachedSheet 链。观察器现在遍历隔离 QA 内可见窗口，以 `stack-mode.quick-picker` / `deep-sky.preflight-refresh` 已知 AX 内容找到实际拥有者并捕获该窗口，记录 `popover`、`popoverIdentifier` 和 `screenshotSurface=popover`；不再拿仍为 key 的筛片 sheet 截图冒充浮层内容。
- 交叉审查补强了完整 override 字典比较、真实聚焦且已开始的参考按住前置条件，以及预检“检查中→完成”和文件头数量的证据，避免把空操作或失败当成通过。
- 最终严格 English/dark 最小 sheet **43/43，通过 71.851 秒**；中文/light 最小 sheet **43/43，通过 72.298 秒**，均为 0 失败、0 跳过。覆盖实际行选择、八次表头排序、方向导航、P/X/U、⌘K/⌘R、底栏与 Toast 撤销、搜索和隐藏页隔离、HUD 缩放、参考帧鼠标/Space 像素变化与恢复、AX 切换、Esc/失焦/隐藏释放、六项外部 AXValue、两个 popover、最终事务恢复和 sheet 关闭。
- 严格前置条件要求起始宽高均大于最小值至少 2 pt；两组最终 `sheet-before-minimum` 均为 **1180×780 pt**，原生角部拖动后 `sheet-minimum` 均为 **980×640 pt**，已经证明实际尺寸转换。此前起点已是最小尺寸的两组归档至 `review-prior-minimum-state/`，不再用作拖动证明；新驱动哈希与具体几何记录在 `final-native-audit.json`。
- 主画布原生回归 **32/32，通过 50.596 秒**，0 失败、0 跳过，使用同一冻结二进制。覆盖缩放/平移、Space/反斜杠临时显示、专注模式与侧栏/检查器命令、文本输入和 sheet 隔离、原图/曝光恢复；证据在 `workspace-interactions/`。
- 两组使用同一应用 `quality-qa-qIAOZEHa`，二进制 SHA256 为 `55730e1ced47f4518949c6e86487f2b408db4995c95ed36a5302bb0d3dd673d6`，链接 SDK 14.0。两组各七张 FITS 的初始指纹、结束检查及本次独立重新读取的 SHA256 一致；输入字节没有改变。
- 已核对两组实际 popover JSON：打开时 `screenshotSurface=popover`，拥有者分别为 `stack-mode.quick-picker` 和 `deep-sky.preflight-refresh`；关闭后 `popover=false` 且 `attachedSheet=true`。英文/中文堆栈浮层均 426×173 pt，预检均 486×377 pt。这些尺寸同时与实际 PNG 像素和 2× backing scale 相符。
- 运行日志并非无诊断：最终严格英文与中文 `driver.log` **各 3 条 AttributeGraph cycle detected，共 6 条**。每组开头两条，另有一条出现在 Toast 撤销通过项之后；这只是日志位置，尚未定位触发源码或根因。两组功能断言通过且未出现挂死，不能据此宣称循环诊断已解决或无潜在影响。

### 最终验证

| 检查 | 最终结果 |
| --- | --- |
| 全量 Swift 测试 | **runner 报告 701 项、17 项条件跳过、0 失败，86.036 秒**；覆盖冻结应用/QA 源码。独立截图/原生驱动调整的验证另计 |
| 默认 PhotonStackMac / PhotonStackQualityQA 构建 | **通过，1.07 / 5.90 秒，无 warning/error**；同一 `quality-qa-qIAOZEHa` / SDK 14.0 provenance |
| 原生 review 交互 | **English/dark 43/43，71.851 秒；中文/light 43/43，72.298 秒**；两组均真实拖动 **1180×780→980×640 pt** |
| 主画布原生回归 | **32/32，50.596 秒，0 失败/跳过**；同一冻结二进制 |
| 运行时诊断 | 中英筛片日志各 **3 条 AttributeGraph cycle detected**；功能断言通过，根因仍未定位 |
| 预检与堆栈模式 popover | **两组通过刷新、完成文件头计数及 Esc 顺序**；实际拥有者窗口已捕获。失败问题分支和关闭时 I/O 计数不在此成功 fixture 的证明范围 |
| 前后 56 张主矩阵及补充组 | 前后各 **56 张**；核心结构化审计 **120 张通过**，最终有效证据共 **296 张 PNG**。更新后的全部组使用同一二进制 SHA256；94 张重点图片视觉验收通过 |
| `git diff --check` / 源码边界 / identifier 集合 | 最终检查通过，旧标识无缺失；没有受保护业务/引擎/持久化代码变更 |

## Identifier diff

相对 Phase 3b 源码提交 `dbabf94`，合并全仓扫描如下。数量表示静态字符串/插值前缀表达式，不是运行时动态控件数量。

| 口径 | Phase 3b | 当前 Phase 3c | 缺失 |
| --- | ---: | ---: | --- |
| SwiftUI | 372 | 387 | 1 项迁入原生 setter，见下文 |
| 原生 setter | 4 | 6 | 0 |
| 合并集合 | 376 | 393 | **0** |

`review.frames`、`review.frame.<原报告序号>`、`review.keep/exclude/auto/undo`、筛选和搜索、深空运行按钮、`stack-mode.quick-picker/star-trails` 均沿用原标识。

`review.compare-reference` 从旧 SwiftUI Toggle 迁到 `ReviewReferenceButton.setAccessibilityIdentifier`，是 SwiftUI 字面扫描唯一的移出项，合并集合仍保留。新增原生表头为 `review.sort.capture/fwhm/eccentricity/noise`；六项指标通过 `review.metric.<id>` 生成，原生行内指标接收 `review.frame.<index>.<metric>` 参数。Toast、预览状态/缩放和测量折叠入口有独立标识。

完整差异与迁移说明见 `artifacts/ui-redesign-phase3c/identifier-diff.json`，原生与 SwiftUI 前后集合分别存档。新菜单没有复制原按钮的 identifier 或快捷键。预检新增 content/completed/method 与 metric 插值前缀；四项指标、完成计数和方法入口各自可定位。

## 截图路径与量化检查

证据目录：`artifacts/ui-redesign-phase3c/`，`index.html` 可查看前后对比。`before/` 为 Phase 3b 的 56 张最终矩阵；`after/` 完整覆盖中文/English、明/暗、1120×720/1440×900、七种主场景，共 56 张。核心 `audit.json` 的 120 张几何、像素尺寸、外观、来源、键窗口及辅助偏好检查全部通过。其余为拼接 8 张、FITS 曲线 4 张、画布交互 48 张、英文与中文筛片交互各 58 张；共 296 张有效 PNG，探索性 probe 和归档旧尺寸图不计入。

截图 setup 使用已经验证的 AX 几何：确认隔离 QA 进程与前台状态，将父窗口移至屏幕上方后，按实测尺寸补偿 sheet 的对称宽度增量并设置 AXSize，最多四次调整，最后严格要求 **1180×780 pt**；不投递全局鼠标事件。`review-default-size-probe-7` 的 1440 pt 场景日志与 JSON 已验证一次从 980×640 到精确 1180×780。此 setup 只用于获得可比截图，用户拖动能力由两组严格原生交互的真实角部拖动 **1180×780→980×640** 独立证明。最终 8 张主矩阵 review、3 张辅助偏好 review 与 1 张 Esc review 已全部重拍并通过审计；默认 sheet 精确为 1180×780，严格交互组最小 sheet 为 980×640。1120×720 / 1440×900 指父窗口尺寸。每组保留 summary、driver.log、PNG/JSON/AX 与 build-provenance.json；旧最小矩阵存于 `review-minimum-matrix/`，此前未验证真实尺寸转换的交互组存于 `review-prior-minimum-state/`。

最终重点视觉覆盖 **94 张**：英文 37、中文 37、补充 20；其中 **21 张最终图片重新逐张实看**，另 **73 张**独立校验与此前已实看 PASS 的 PNG 字节完全一致后继承结论。最终新增图包括测量记录、预检完成与方法展开/收起，以及全部 8 张拼接图；无剩余布局阻断。逐文件 SHA、审查方式及观察在 `visual-review-final-{en,zh,extra}.md`。旧失败候选保留于 `candidate-kChy82Qu/`；最终入口链接到冻结 `candidate-qIAOZEHa/`，不混用构建。

| 量化检查 | 最终结果 |
| --- | --- |
| 最多 1 个 prominent | 源码及最终截图通过：批处理与 HUD 为次级，主窗口/独立 sheet 各只保留当前唯一主操作 |
| 主画布可用高度 | 最终 JSON 实测：1440×900 的画布为 **781×830 pt**，1120×720 为 **461×650 pt**；相对最初 624 pt 高度增加 **206 pt**，超过 +120 pt 目标 |
| 最小尺寸中英文完整性 | 通过：主窗口 1120×720、筛片最小 980×640 的四列、六指标、两行工具区和固定底栏完整；长依据展开并滚入可见区。长文件名和行内摘要按设计省略，完整内容保留在详情/帮助中 |
| 预览底色 / GroupBox | 当前扫描只剩蒙版像素的 `Color.black` 及统一主题 DesignSystem 预览内的 GroupBox；本阶段未引入裸预览底色或 GroupBox |
| Esc | **中英真实事件通过**：popover 先关闭且 sheet 保留，参考先释放，最后关闭 sheet；忙碌约束源码保持。其它已迁移 sheet 见 [Phase 2 弹窗审计](phase2-sheet-audit.md)，导出见 [Phase 3b 报告](phase3b-report.md) |
| 快捷键 | [快捷键表](phase3c-shortcuts.md) 与菜单接线完成；中英 P/X/U、⌘K/⌘R、方向键、搜索及隐藏页隔离通过；无新增全应用单键绑定 |
| VoiceOver / AX | **中英六项外部 AXStaticText/AXValue 通过**，HUD 和参考 AX 切换通过；未实听 VoiceOver 播报 |
| 三种辅助偏好 | 各 1 张最终 review 截图；进程内模拟实际 SwiftUI 环境，并断言每次只有目标偏好启用；结构化检查通过，未改变系统设置 |

## 遗留范围与验证边界

最终中英原生审片流程、完整主矩阵及重点视觉验收均通过。没有生产应用安装、模型/算法修改或真实天文画质验收。完整测试中的 17 项条件跳过不能视为已执行。已准备的成功分析七帧 fixture 不覆盖缺失/迟到/失败参考帧、所有历史证据变体、数值参数文本编辑、嵌套保护 sheet、应用失活和多窗口；这些需要补充场景或明确保留边界。

闭合预检“不执行头读取/CLI”的源码保护不等同运行时 I/O 计数证明；若没有服务计数或进程/文件遥测，报告只能说明静态检查。参考帧首次解码延迟、真实 VoiceOver 播报和物理手势尚未实测。默认 GUI 使用与打包一致的 SDK 14.0 兼容路径；现代 glass-linked 合成器截图不在既有 NSView snapshot 证据范围内。

Phase 3c 当前两组筛片日志各有 3 条 AttributeGraph 诊断，已单独保留并记录，尚未定位根因。Phase 3b 比较 sheet 也曾出现同类诊断，但没有证据证明同源；不能称其已消除，也不能把编译无警告误写成运行日志无诊断。
