# Windows 控制台降级路径补全 + 结果接入 doctor

## Description
**现状**：`src/ui/terminal.zig:133 enableVirtualTerminal()` 已调用 `SetConsoleOutputCP(65001)` / `SetConsoleCP(65001)` / `SetConsoleMode(ENABLE_VIRTUAL_TERMINAL_PROCESSING)`。缺失的是失败路径的可观测性与降级。

本 issue：
1. `enableVirtualTerminal()` 返回结构化结果 `ConsoleSetup{ utf8_out: bool, utf8_in: bool, vt: bool, vt_state }`（而非丢弃返回值）
2. VT 开启失败（1903 前的 conhost）时：TUI 使用 16 色渲染、禁用光标控制序列、不发送鼠标追踪
3. 结果存入 `TerminalProbe.Report`（`vt`、`utf8` 字段），`zpi doctor` 显示

## Acceptance Criteria
- [ ] `enableVirtualTerminal()` 返回 `ConsoleSetup`；`SetConsoleOutputCP`/`SetConsoleCP`/`SetConsoleMode` 任一返回 0 时对应字段为 false
- [ ] VT 不可用时：`theme` 输出 16 色 SGR（`\x1b[3xm`/`\x1b[9xm`）替代 truecolor；不发 `\x1b[?1000h`/`?1002h`/`?1006h` 鼠标序列；不发 `\x1b[<u` 键盘协议
- [ ] 降级不崩溃、不死循环；`zpi doctor` 在 `degradations` 中列出 `16-color`、`no-vt`
- [ ] 单元测试：模拟 `ConsoleSetup{vt=false}` 时渲染器不产生 truecolor 序列
- [ ] Windows 交叉编译通过
- [ ] **真机验证**（Win10 1903 前的 cmd，如能找到）：中文显示正确，颜色为 16 色但可读

## Dependencies
Issue #1

## Type
ui

## Priority
medium

## SPEC Reference
§4.2 Terminal Report · §1.3 发现 1

