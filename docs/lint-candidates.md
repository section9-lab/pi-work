# Lint 候选规则

这张表记录“量过、但暂时不阻断”的规则。新增规则先跑：

```bash
scripts/lint.sh shadow <rule>
```

观察误报率、修复成本和存量分布后，再决定是否进 `.swiftlint.yml`。不要因为 SwiftLint 有这条规则就直接开启。

数据日期：2026-12-03；统计范围：`.swiftlint.yml` 的 `included`（`PiWork` + `PiWorkTests`），SwiftLint 0.65.1。

| 规则 | 存量 | 文件数 | 结论 | 原因 |
|---|---:|---:|---|---|
| `force_unwrapping` | 40 | 13 | 影子候选 | 31 条在测试里，测试用 `!` 很常见；先观察新代码是否真的需要 |
| `discouraged_optional_boolean` | 34 | 10 | 影子候选 | 多数是协议解码的 `Bool?`，`nil` 和 `false` 语义不同，直接改会造成错误 |
| `file_name` | 16 | 16 | 影子候选 | 一个文件声明多个类型是有意为之；先看误报清单再决定 |
| `closure_end_indentation` | 4 | 3 | 不启用 | `swiftlint --fix` 会产出难看的缩进和尾随空格，修复质量不可接受 |
| `multiline_arguments` | 541 | 49 | 不启用 | 纯格式化噪声，交给 formatter，不交给 lint |
| `explicit_type_interface` | 4541 | 159 | 不启用 | 会把预算变成垃圾场，且与当前代码风格冲突 |

## 已采用

- `sorted_imports`：先用 `swiftlint --fix` 清掉 76 条，再设为 opt-in；当前 0 条存量。
- `convenience_type`：修掉 1 条后开启；当前 0 条存量。
- `redundant_string_enum_value`：0 条存量，直接开启。
- `force_cast` / `force_try`：使用 SwiftLint 内置 AST 规则并设为 `error`，删掉重复的自定义正则。

## 下一步

1. 用 `scripts/lint.sh shadow force_unwrapping` 观察 1-2 周。
2. 如果新代码的强制解包确实造成过问题，再入预算。
3. 业务不变量（会话 reconcile、取消、ACP capability、分析埋点白名单）优先写成 XCTest，不要写成正则。
