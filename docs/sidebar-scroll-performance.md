# 侧边栏（项目列表 / Session 列表）滚动成本

状态：调查记录，2026-12-03。本文不改行为，只解释“0.1.59 已经修过，为什么滚动仍可能卡”。

## 先说结论

0.1.59 的修复解决的是**失效频率**：流式文本 delta 不再每 80 ms 重建 `ContentView` / Sidebar / Detail。
它没有降低**单个滚动帧的成本**。侧边栏仍是 native `List`（`NSTableView`），滚动时每个新复用的 cell 仍要：

1. 建立/复用 SwiftUI hosting view；
2. 求值一遍自定义行 body；
3. 布局并绘制这一行。

所以“修复过”和“滚动帧变便宜”不是同一件事。

## 已经修掉的部分（0.1.59）

提交：`319a522 Keep streaming content out of workspace chrome`

- `SessionStore.workspaceUpdates`：只在 run state、descriptor 或显式操作变化时发布；纯文本 delta 不再发布。
- `ContentView` 改订阅 `workspaceUpdates`，不再订阅 `recordUpdates`。
- `unreadState` 先比较再写入，避免无变化的重建。
- Sidebar 行改为按值 `Equatable`：`NavRow`、`ChatSessionRow`、`FolderRow`、`WorkSessionRow`、`WorkSessionListToggleRow`。

代码位置：

- `PiWork/Core/Agent/SessionStore.swift:1779`（`workspaceUpdates`）
- `PiWork/Core/Agent/SessionStore.swift:3328-3334`（`workspaceChanged` 才 `objectWillChange`）
- `PiWork/App/Root/ContentView.swift:57-69`（只订阅 workspace 更新）
- `PiWork/Features/Sidebar/Views/SidebarView.swift:452-508, 513-614, 622-684`（行级 Equatable）

0.1.59 发布说明也记录了同一结论：`docs/releases/0.1.59.md`。

本机验证（不是推断）：

```bash
defaults read /Applications/PiWork.app/Contents/Info CFBundleShortVersionString
# 0.1.59
```

所以当前运行的这个 App **已经包含** 0.1.59 的侧边栏脱耦修复；仍卡 ≠ 那个修复没生效，而是还剩另一层成本。

## 滚动时仍然存在的成本（按嫌疑排序）

### 1. 每个 cell 的自定义 SwiftUI 行渲染

侧边栏不是 native cell 绘制，而是每行一个 SwiftUI `Button` + 自定义 `ButtonStyle`：

- `PiWork/Features/Sidebar/Views/SidebarView.swift:86, 140`：两处 `List`。
- `PiWork/Features/Sidebar/Views/SidebarView.swift:506-508, 612-614, 682-684`：每行 `.compositingGroup()` + `.listRowInsets(EdgeInsets())` + `.listRowBackground(Color.clear)`。
- `PiWork/Core/UI/AppTheme.swift:104-126`：每行套 `RoundedInteractionButtonStyle`，包含：
  - 3 个 `adaptiveRoundedShape(...)`（background / overlay / contentShape）；
  - `.scaleEffect(...)`；
  - `.animation(.easeOut(duration: 0.1), value: visualState)`。
- `PiWork/Core/UI/AdaptiveCornerShape.swift:12-20`：`adaptiveRoundedShape` 返回 `AnyShape`；macOS 26 上是 `AnyShape(ConcentricRectangle(...))`。

`AnyShape` 会擦除具体 Shape 类型；每行 3 个实例意味着布局/路径无法走具体类型的快速路径。`compositingGroup()` 又给每行增加一个离屏合成层。`Equatable` 只能让“输入没变的、仍存活的视图”跳过 body；`NSTableView` 复用 cell 时，新建的 hosting view 仍要完整走一遍。

### 2. macOS 26 的玻璃背景

- `PiWork/Features/Sidebar/Views/SidebarView.swift:212-220`：`NativeSidebarBackdropStabilizer` 在 macOS 26 上查找并隐藏外层 `NSGlassEffectView` 的 backdrop。
- `NSGlassEffectView` 本身仍在 List 后面，滚动时内容在玻璃上移动，模糊/合成由 WindowServer 承担。

这条在 macOS 26 上比 macOS 15 更可疑，但没有同一台机器上关闭玻璃的 A/B，不能下定论。

### 3. 列表数据/结构仍会刷新

`workspaceUpdates` 只过滤了纯文本 delta，但以下仍会让 Sidebar body 重算：

- run state 变化（开始/结束/失败）；
- descriptor（标题等）变化；
- 显式 store 操作、项目/会话增删；
- `projectStore` 的 `objectWillChange`。

这些不是每帧，但在一边跑 agent、一边滚列表时，会与滚动帧叠加。`SidebarView` body 里还会为每个项目现场计算 `SidebarSessionList`（`SidebarView.swift:146-154`），项目多时会增加一次 body 的固定成本。

### 4. 没有滚动门禁

0.1.59 的验证是 165 个选中单元测试，`docs/releases/0.1.59.md` 自己也写了：全量 XCTest 仍有一个既存的滚动时序测试失败。仓库目前没有“侧边栏滚动 10 秒 / 50 个项目行”的 CPU 或帧率门禁；`scripts/benchmark-*` 也不覆盖 Sidebar。没有门禁，回归只能靠手感发现。

## 本机采样证据（有限）

2026-12-03 19:29，Release 0.1.59，5 秒 `sample`（符号被 strip）：

- 主线程 3855 个样本，3215 个在 `CA::Transaction::commit` / `NSDisplayCycleFlush`；
- 2010 个在 `-[NSView updateConstraintsForSubtreeIfNeeded]`；
- 1236 个落在 `ScrollViewUtilities.sizeThatFits(in:contentComputer:axes:)`。

这说明主线程仍被“约束更新 + ScrollView 测量”占住，但 Release 符号剥掉了 Swift 函数名，**无法区分这部分是侧边栏 List 还是 transcript**。要确认侧边栏，必须用 Debug 构建并只滚侧边栏采样。

命令骨架：

```bash
PID=$(pgrep -f "/Applications/PiWork.app/Contents/MacOS/PiWork" | head -1)
sample "$PID" 5 -mayDie > /tmp/sidebar-sample.txt
# 在 5 秒内只上下滚侧边栏
```

看这些符号：

```text
SidebarView.body
ChatSessionRow / WorkSessionRow / FolderRow
RoundedInteractionButtonBody
adaptiveRoundedShape / AnyShape
NSGlassEffectView
NSTableView / NSOutlineView
NSHostingView._willUpdateConstraintsForSubtree
ScrollViewUtilities.sizeThatFits
```

## 下一步（未执行）

1. Debug 构建 + 真实触控板滚动采样，先确认成本在 Sidebar 行还是 transcript。
2. A/B：去掉每行 `compositingGroup`、`scaleEffect`、隐式 animation，并把 `AnyShape` 换回具体 shape；比较 10 秒滚动 CPU 增量。
3. A/B：保留 `List` 但改用系统 `listRowBackground` / 纯 `Label` 行，减少每 cell 的 SwiftUI 宿主数量。
4. 若仍是 List cell 成本，再评估 `ScrollView` + `LazyVStack` 或 AppKit `NSTableView` 行宿主。
5. 加门禁：50 个项目的 Work 列表，10 秒连续滚动，CPU 增量上限 + `sample` 主线程空闲下限。

在这些测量/门禁补上之前，只能说 0.1.59 修掉了“无效重建”，不能说侧边栏滚动已经被证明流畅。
