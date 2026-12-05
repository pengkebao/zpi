# tui_mode=auto：conhost 自动降级 regular 模式 + ZPI_ALT_SCREEN 覆盖

## Description
`src/core/config.zig` 的 `TuiMode` 新增 `auto` 并作为默认值；TUI 启动时根据 issue #1 的 `TerminalProbe.Report` 解析为 `regular`（主屏幕 inline，输出留在滚动回溯区）或 `fullscreen`。环境变量 `ZPI_ALT_SCREEN=0|1` 优先级最高。

**现状**：`tui.zig:5084` 已支持 `tui_mode = regular`（pi 的 TuiMainScreen：单文档、视口为末 h 行、无 `?1049h`）。本 issue 不改 regular 模式的渲染逻辑，只改"何时进入它"。

**解析规则**（SPEC §5.5）：
```
ZPI_ALT_SCREEN=0      → regular
ZPI_ALT_SCREEN=1      → fullscreen
tuiMode=regular       → regular
tuiMode=fullscreen    → fullscreen
tuiMode=auto (默认)   → conhost 且 vt=false → regular；否则 fullscreen
```

## Acceptance Criteria
- [ ] `TuiMode` 枚举：`auto | regular | fullscreen`；settings.json 缺省与 `auto` 字符串均解析为 `.auto`；序列化写回 `"auto"`
- [ ] `ZPI_ALT_SCREEN` 覆盖如上表；非法值打印一行警告并忽略
- [ ] regular 模式启动时不发送 `\x1b[?1049h`、`\x1b[2J`；退出时不发送 `\x1b[?1049l`
- [ ] regular 模式下流式输出只追加（不清除已有行），输入行每轮重绘
- [ ] 启动时若 auto 解析为 regular，在首帧上方打印一行灰色提示：`终端不支持备用屏幕，已切换 inline 模式（ZPI_ALT_SCREEN=1 可强制全屏）`
- [ ] TUI 测试套件新增 ≥ 3 例：auto+conhost → regular；auto+其它 → fullscreen；env 覆盖优先于配置
- [ ] 现有 1046 测试全部通过；`zig build` 与 Windows 交叉编译通过
- [ ] **真机验证**（Win10 cmd，需用户提供环境）：运行 3 轮对话后退出，窗口里能看到全部历史

## Dependencies
Issue #1

## Type
ui

## Priority
high

## SPEC Reference
§5.5 自动降级 · §3.3 配置新增 · §3.4 Migration

