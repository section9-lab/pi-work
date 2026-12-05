# Lint、格式化与钩子

## 为什么是这套

- **SwiftLint**：规则多、能写 `custom_rules`（正则 + `match_kinds` + 按目录生效）、有 `--strict` 和 baseline 机制，是“把团队约定写成可执行检查”最省事的入口。
- **swift-format**（Xcode 自带 `xcrun swift-format`）：只做格式化、没有自定义规则。本仓**只对新增文件**启用，避免一次性重排存量文件把 blame 冲掉。
- 没有引入 SwiftFormat（第三方格式化器）：一个格式化器已经够了，多一个依赖只会多一份冲突。

## 文件

- `.swiftlint.yml`：规则配置（默认规则 + 7 条 opt-in + 5 条自定义规则）
- `.swiftlint-version`：固定 SwiftLint 版本（当前 `0.65.1`）
- `.swift-format`：新增文件的格式化配置（4 空格、160 列）
- `scripts/lint-budget.json`：存量违规预算，按「规则 + 文件 → 条数」记录（当前 37 组 / 61 条）。**只对预算之外的新违规生效**
- `scripts/lint_gate.py`：读 SwiftLint 的 JSON 报告，跟预算比条数；`check` / `write` / `summary` 三个动作
- `scripts/test_lint_gate.py`：预算闸自身的单测（`scripts/check-local.sh` 会跑）
- `scripts/lint.sh`：`staged` / `all` / `files <paths>` / `baseline` / `fix` / `shadow <rule>`
- `scripts/install-swiftlint.sh`：下载并校验固定版本的 SwiftLint 到 `build/`
- `scripts/format-new.sh`：只格式化新增的 Swift 文件（`--check` 只检查）
- `scripts/check-local.sh`：复现 release workflow 的 `validate` job（含 tag 与 `MARKETING_VERSION` 一致性检查）
- `.github/workflows/lint.yml`：PR 和 `main` push 的 SwiftLint + 新文件格式门禁
- `.githooks/pre-commit`、`.githooks/pre-push`
- `scripts/install-hooks.sh`：`git config core.hooksPath .githooks`

## CI

`Lint` workflow 在 `pull_request` 和 `push main` 上跑：

1. `scripts/install-swiftlint.sh` 安装固定版本。
2. `LINT_REQUIRED=1 scripts/lint.sh all`。
3. `scripts/format-new.sh --check` 检查相对 `origin/main` 新增的 Swift 文件。

release workflow 的 `validate` job 也跑同一套 SwiftLint 门禁，tag 不能绕过。CI 里**版本不一致直接失败**，否则预算会因 SwiftLint 版本差异抖动。

本地第一次使用可以先装固定版本：

```bash
scripts/install-swiftlint.sh
SWIFTLINT_BIN="$(scripts/install-swiftlint.sh)" scripts/lint.sh all
```

`scripts/lint.sh` 会优先使用 `SWIFTLINT_BIN`，其次 `build/swiftlint-<version>/swiftlint`，最后才找 PATH 里的 `swiftlint`。

## 钩子如何工作

`pre-commit`（毫秒~秒级）

1. `git diff --cached --name-only --diff-filter=ACMR -- '*.swift'`
2. `swiftlint lint --config .swiftlint.yml --reporter json --output <tmp> -- <这批文件>`
3. `python3 scripts/lint_gate.py check --partial --report <tmp>`：这批文件里出现预算之外的违规就失败（error 和 warning 都算）

`pre-push`

- 从 stdin 读 git 给的 ref 列表。`refs/tags/v*` → `scripts/check-local.sh <tag>`；否则 lint 分支相对 `origin/main` 改动的 Swift 文件
- **git 没有 `pre-tag` 钩子**，所以 tag 的检查只能在 push 时做。真正的“打 tag 前”检查请用 `scripts/check-local.sh v0.1.62` 再 `git tag`

## 预算机制（为什么不用 SwiftLint 自带的 baseline）

SwiftLint 的 `--baseline` 按**文件 + 行号 + 消息文本**匹配，这对尺寸类规则是错的：

- `file_length` 的违规报在**文件最后一行**，消息里写着「currently contains 5767 lines」
- 于是文件少一行（5765），行号和文本同时变 → 这条存量违规就被当成新违规
- 同一个坑还有 `type_body_length`、`function_body_length`、`cyclomatic_complexity`：被测的东西一改大小，文本就变

实测过：给一个带存量 `file_length` 的文件尾部加一行注释，旧机制立刻红；`ChatView.swift` 那几条就是这么一直卡着 `scripts/check-local.sh` 的。

所以改成**按条数**记预算：`scripts/lint-budget.json` 里每个 `规则|文件` 一个数字。

- 同规则、同文件、条数不超 → 放行，行号和消息怎么漂都无所谓
- 多一条，或出现了从没有过的「规则 + 文件」→ 失败，并打印预算/当前条数
- 部分文件模式（`staged` / `files`）加 `--partial`，不会把没 lint 的文件误报成“债还清了”

已知取舍：**在同一文件同一规则下修掉一条、又加一条，会被放过**。因为键里不含行号和文本，这是为了让 key 稳定必须付的代价；这种交换只能靠 code review。

主动还债后跑 `scripts/lint.sh baseline` 收紧预算，把 diff 一起提交。升级 SwiftLint 后也建议重跑一次并与升级分开提交，便于看清版本差异带来的条数变化。

## 加一条新规则

1. 先量存量，不要直接改配置：

```bash
scripts/lint.sh shadow force_unwrapping
```

`shadow` 只报告命中条数和每个文件的分布，不返回失败，也不写预算。

2. 在 `.swiftlint.yml` 里加规则。自定义正则规则示例：

```yaml
  no_hardcoded_timeout:
    name: "No hardcoded timeout"
    regex: 'asyncAfter\(deadline: \.now\(\) \+ 1'
    message: "超时值放进常量，别写魔法数。"
    severity: warning
```

3. 影子观察 1-2 周，确认误报率和修复成本可接受。
4. 要阻断时：`scripts/lint.sh baseline`，把预算更新和规则一起提交，并在 `docs/releases/*.md` 里说明。
5. 让 AI 遵守：规则只对“新代码”有效，所以同步在 `AGENTS.md` 的硬规则里写一句。

需要“只报告、不阻断”的过渡期时，可以手动跑：

```bash
python3 scripts/lint_gate.py check --advisory --report <json> \
  --budget scripts/lint-budget.json --root .
```

## 格式化策略

- **新增文件**：`scripts/format-new.sh` 用 `.swift-format` 格式化。CI 用 `--check`。
- `.swift-format` 关闭了 `OrderedImports`：SwiftLint 的 `sorted_imports` 负责 import 顺序，两者对 `@testable import` 的排序规则冲突。
- **存量文件**：不主动重排。确实要大改时，单独一个 commit 格式化，不和逻辑改动混在一起。
- **局部修复**：`scripts/lint.sh fix [paths...]` 只跑 SwiftLint 的安全 auto-fix；不传路径时只修暂存文件。改完必须重新编译和测试。
- 本次已用 `swiftlint --fix --only-rule sorted_imports` 一次性清掉 76 条存量，之后 `sorted_imports` 只拦新增。
- 当前 `.swiftlint.yml` 仍关闭 `trailing_comma`，因为全仓格式化尚未启用。

## TypeScript（Agent Host）

Swift 的预算机制不适用于这里：`AgentHost` 目前**零违规**，所以不需要 baseline，规则直接阻断。

两个工具，分工明确：

- **Biome**（`AgentHost/biome.json`）：格式化 + 便宜的 correctness/style 规则。单二进制、毫秒级，pre-commit 跑得起。
- **ESLint + typescript-eslint**（`AgentHost/eslint.config.js`）：需要类型信息的规则。全量约 5 秒，只在 pre-commit 的暂存文件和 CI 全量跑。

规则来源不是“推荐列表照抄”，而是这次审计里真实踩过的坑：

| 规则 | 拦住的错误 | 现状 |
|---|---|---|
| `@typescript-eslint/no-floating-promises` | 没人 await 的 promise（失败会静默丢失） | 0 违规 |
| `@typescript-eslint/switch-exhaustiveness-check` | 判别联合漏分支 | 1 处有意保留（见下） |
| `@typescript-eslint/prefer-readonly` | 本该不可变的字段 | 0 违规 |
| `no-restricted-syntax: TSAsExpression > TSAsExpression` | `as A as B` 双断言绕过类型系统 | 4 处，全部带理由的 inline 例外 |
| `no-restricted-syntax: ok === false` | 重新引入死的 `{ ok: false }` 响应分支 | 0 违规 |
| `@typescript-eslint/no-explicit-any` | `any` | 1 个具名别名 `HeterogeneousToolDefinition` |
| `@typescript-eslint/no-unused-vars` | 未用参数/变量（`_` 前缀豁免） | 0 违规 |

inline 例外只允许两种写法，且必须写理由：

```ts
// eslint-disable-next-line no-restricted-syntax -- headless theme implements only what the renderer calls
// biome-ignore lint/suspicious/noExplicitAny: heterogeneous tool registry
```

### 命令

- `scripts/lint-ts.sh`：暂存文件（pre-commit 调用）
- `scripts/lint-ts.sh all`：全仓（CI / `check-local.sh`）
- `scripts/lint-ts.sh files AgentHost/src/Foo.ts`：指定文件
- `scripts/lint-ts.sh fix [paths...]`：安全 auto-fix（只做 Biome lint `--write`，不改语义）
- `scripts/lint-ts.sh format-new [--check]`：只格式化新增文件

`AgentHost/package.json` 里也有等价入口：`bun run lint` / `bun run lint:fix`。

### 格式化策略

和 Swift 一致：**只格式化新增文件**。存量 16k 行不是 formatter-clean，一次性重排会把 blame 冲掉。
新增文件由 `scripts/lint-ts.sh format-new --check` 在 CI 校验（相对 `origin/main`）。

### 为什么关掉几条

- `no-control-regex`（ESLint）与 `noControlCharactersInRegex`（Biome）：`pi-session-handle.ts` 的 ANSI 转义清洗正则必须匹配 `\u001B` / `\u0007`，这是刻意为之。
- `noThenProperty`（测试）：扩展配置测试里的 `then:` 是 JSON Schema 关键字，不是 thenable。
- `noNonNullAssertion` / `noImplicitAnyLet`（仅 `tests/`）：测试夹具里的假对象需要这些写法。
- `await-thenable`（仅 `tests/`）：夹具故意 `await` 一个 void 帮助函数来固定顺序。

## 候选规则（暂不阻断）

见 `docs/lint-candidates.md`。目前 `force_unwrapping`、`discouraged_optional_boolean`、`file_name`、`closure_end_indentation` 都只作为影子候选，因为存量或误报成本还不能接受。

## 能力边界

- 自定义规则是**正则**，不能跨行、不看类型信息。需要语义检查（“新的 ViewModel 必须 `@MainActor`”“不许跨层调用某函数”）时，两条路：
  - 写一个基于 SwiftSyntax 的小命令行工具（Apple 官方库），挂到 `scripts/lint.sh` 里
  - 或者沿用本仓已有做法：把架构约束写成 XCTest（例如 `PiWorkTests/SidebarHoverActionsTests.swift:620-634` 直接断言源码结构）
- `source.contains` 形式的测试很脆：改缩进就断，注释里出现同样的字符串也能通过。新加架构约束优先写成行为测试；必须检查源码结构时，集中到 AST helper，而不是继续散落字符串匹配。
