# #19: 主题后端——get_state.theme + theme_changed

## Description
GUI 自动应用 pi 当前主题（只读，2A 方案）。后端负责解析 pi 主题并序列化给前端。

设计（SPEC 2.2C / 3.2 / 4.2 / 4.3）：
- `theme.zig` 新增 `toJson(alloc, *const Theme) ![]u8`：把 10 个 GUI 需要的 token 序列化为 JSON 对象，`Value.rgb` → `"#rrggbb"`，`Value.indexed` → 内置 16 色 CSS 映射，`Value.terminal` → 省略该 key
- 10 个 token（与现有 CSS 变量一一对应）：accent, text, bg, userMessageBg, border, success, error, warning, muted, dim
- `bg` 在 pi Token enum 里不存在 → 按主题 `appearance` 硬编码映射（dark→#0f1113, light→#f5f5f5）
- `rpc.zig`：`get_state` 响应加 `"theme":{"name":"...","tokens":{...}}`；加载 = `cfg.theme_name`（默认 "dark"）→ builtin_dark/light 或 `loadCustomTheme`
- 加载/解析失败 → 字段静默省略（前端用默认，不报错）
- TUI 的 `/themes` 切换成功后 publish `{"type":"theme_changed","name":"..."}` SSE 事件（仅事件名，tokens 不内联——前端收到后重拉 get_state）
- 复用现有 `theme.fromJson` / `loadCustomTheme`（含 named color → rgb 解析，TUI 已验证）

## Acceptance Criteria
- [ ] `test_theme_json.zig`：builtin dark 的 toJson 输出含 10 个 token 且为合法 `#hex`
- [ ] 自定义主题缺 token → JSON 省略对应 key（不报错）
- [ ] `get_state` 返回 theme 字段（正常配置时）；主题文件损坏时字段省略且启动正常
- [ ] TUI `/themes` 切换后 publish theme_changed 事件（有测试或手动验证）
- [ ] `zig build` + `zig build -Dtarget=x86_64-windows` 通过

## Dependencies
无

## Type
backend

## Priority
high

## SPEC Reference
tasks/spec-0.2.0.md §2.2C, §3.2, §4.2, §4.3, §9.1
