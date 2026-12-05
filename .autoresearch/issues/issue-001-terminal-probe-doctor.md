# TerminalProbe 终端能力探测模块 + `zpi doctor` 子命令

## Description
新增 `src/ui/terminal_probe.zig`，从环境变量和（Windows 下）控制台 API 读取终端能力，产出一份 `Report`。它是 `zpi doctor` 和 TUI 自动降级（issue #2）的共同基础。

**现状**：`src/ui/terminal.zig` 已有 `vt_state`（`.ok / .no_console / …`）与 UTF-8 代码页设置，但结果没有集中暴露；探测逻辑散落在 TUI 启动路径。

**探测输入**：`TERM`、`COLORTERM`、`TERM_PROGRAM`、`WT_SESSION`、`TMUX`、`STY`、`ConEmuANSI`、`ANSICON`、`ZPI_ALT_SCREEN`；Windows 下 `GetConsoleMode` / `GetConsoleOutputCP` 结果。

**输出 `Report`**（SPEC §4.2）：
```json
{"terminal":"conhost|windows-terminal|apple-terminal|iterm|vscode|tmux|screen|linux-console|xterm-like|unknown",
 "color":"truecolor|256|16","utf8":true,"vt":true,"altScreen":false,
 "cjkWidth":"calibrated|default","degradations":["inline-mode","256-color"],"suggestion":"zpi gui"}
```

## Acceptance Criteria
- [ ] `src/ui/terminal_probe.zig` 提供 `pub fn probe() Report` 与 `pub fn toJson(report, alloc) ![]u8`
- [ ] 终端识别覆盖：conhost（Windows 且无 `WT_SESSION`/`TERM_PROGRAM`/`ConEmuANSI`）、windows-terminal（`WT_SESSION`）、apple-terminal（`TERM_PROGRAM=Apple_Terminal`）、iterm（`TERM_PROGRAM=iTerm.app`）、vscode（`TERM_PROGRAM=vscode`）、tmux（`TMUX`）、screen（`STY`）、linux-console（`TERM=linux`）、xterm-like（其它 `TERM` 非空）、unknown（`TERM` 为空且非 Windows）
- [ ] 颜色：`COLORTERM=truecolor|24bit` → truecolor；`TERM` 含 `256color` → 256；否则 16
- [ ] `zpi doctor` 子命令：打印人类可读报告（终端 / 颜色 / UTF-8 / VT / 备用屏幕 / CJK 宽度 / 生效降级），有降级时追加一行"建议：使用 zpi gui"
- [ ] 退出码：始终 0（诊断不是错误），除非 `--json` 解析失败
- [ ] `zpi doctor --json` 输出上述 JSON（供 `GET /api/terminal-report` 复用）
- [ ] `zpi --help` 列出 `doctor`
- [ ] 单元测试 ≥ 6 组环境变量组合（用 `probeFrom(env_map, platform)` 可注入形式，不依赖真实环境）
- [ ] `zig build` 与 Windows 交叉编译通过

## Dependencies
None

## Type
backend

## Priority
high

## SPEC Reference
§4.2 Terminal Report · §2.2 TerminalProbe · §5.5
