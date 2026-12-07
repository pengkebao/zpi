# #20: 主题前端——applyTheme

## Description
前端应用后端下发的 pi 主题（依赖 #19 的 get_state.theme）。

设计（SPEC 2.2C）：
- `state.js`：`case 'get_state'` 存 `state.theme`；新增 `case 'theme_changed'` → 重新拉 `get_state`（事件只带 name，tokens 重拉）
- `render.js` 新增 `applyTheme(tokens)`：token key → CSS 变量映射表（accent→--accent, text→--text, bg→--bg, userMessageBg→--user-bg, border→--border, success→--ok, error→--err, warning→--warn, muted→--muted, dim→--dim），`document.documentElement.style.setProperty` 覆盖
- 缺失 token 不动（保留 CSS 默认值，不白屏）
- boot 时 get_state 返回后调用一次
- 顺带删除 `#cwd` 的"解码回退"分支（#18 后真实 cwd 总能从项目列表解析）

## Acceptance Criteria
- [ ] e2e `theme.spec.mjs`：测试 agent dir 写自定义主题（accent 用 `#123456`）→ boot → 断言 `getComputedStyle` 的 `--accent` 解析为 rgb(18,52,86)
- [ ] 未配置主题（默认 dark）→ 现有 CSS 默认值不变
- [ ] 自定义主题缺部分 token → 缺失项保留默认，不白屏
- [ ] `theme_changed` 事件到达后重拉 get_state 并重应用（可手动验证或 e2e）
- [ ] 现有 9 个 e2e spec 全绿
- [ ] `zig build` 通过（静态资源 embed 需重编译）

## Dependencies
#19（get_state.theme 字段）

## Type
frontend

## Priority
high

## SPEC Reference
tasks/spec-0.2.0.md §2.2C, §5.1(applyTheme), §9.2
