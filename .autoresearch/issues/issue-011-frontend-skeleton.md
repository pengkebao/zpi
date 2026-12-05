# 前端骨架：连接 SSE、首屏三栏、调色板、会话列表与恢复

## Description
创建 `src/gui/web/`：`index.html`、`app.css`、`app.js`（入口/连接）、`state.js`（reducer）、`render.js`（DOM 更新）。原生 ES Modules，零依赖，零构建。

**布局**（PRD §6，< 900px 右栏折叠为抽屉）：左 260px 项目/会话栏（可折叠）· 中对话区 + 输入区 · 右 360px 变更栏（本 issue 放空态占位）。

**调色板**：CSS 变量取自 `src/ui/theme.zig` dark：`--bg #0f1113`、`--accent #a798d7`、`--user-bg #213b49`、`--border #5fa8cc`、`--ok #68b78d`、`--err #ea7f81`、`--warn #cd9a22`、`--text #dee0e1`、`--muted #9da5a9`。注释标明来源。

**连接**：`EventSource('/api/events')`；断线自动重连（浏览器内建）；收到 `gap` → 调 `get_messages` 重建。

**会话列表**：`list_sessions`（如 RPC 尚无，新增命令，返回 cwd 分组的会话元数据）→ 按项目分组渲染 → 点击 `switch_session` → `get_messages` 加载历史。当前会话 id 存 `localStorage`，刷新恢复。"新会话" → `new_session`。

## Acceptance Criteria
- [ ] `src/gui/web/` 五个文件；`grep -c "http" *.js *.css` 不含外链（零第三方依赖）
- [ ] 首屏三栏渲染；无会话时左栏/右栏显示空态文案；对话区显示欢迎语 + 输入框
- [ ] 页面加载到可输入 ≤ 500 ms（DevTools Performance 验证）；无 console error
- [ ] SSE 连接建立（`/api/events` 200，DevTools Network 可见）；断网后自动重连
- [ ] 会话列表按 cwd 分组、可折叠、当前高亮；点击切换并加载历史（≤ 1 s / 100 条）
- [ ] 新会话按钮创建并清空对话区；会话标题取首条用户消息前 30 字
- [ ] 刷新页面恢复到当前会话
- [ ] Playwright `first-screen.spec`：1280 与 390 宽度截图无布局错乱；`sessions.spec`：创建 2 个会话 → 切换 → 刷新 → 仍在第 2 个
- [ ] `zig build` 通过，二进制增量（含嵌入）≤ 600 KB

## Dependencies
Issue #7, #8

## Type
frontend

## Priority
high

## SPEC Reference
§2.2 web/ · §8.2 前端优化 · §4.1 SSE · §5.6 断线重连

