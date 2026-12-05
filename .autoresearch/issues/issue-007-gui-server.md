# GuiServer：thread-per-connection、路由、静态嵌入、/api/health、打开浏览器

## Description
新增 `src/gui/server.zig`、`src/gui/embed.zig`、`src/gui/browser.zig`，以及 `main.zig` 的 `gui` 子命令。

**`zpi gui` 参数**：`--port <n>`（默认 0 随机）、`--host <addr>`（默认 127.0.0.1）、`--no-browser`、`--allow-origin <list>`（issue #10 用）。

**启动序列**（SPEC §5.1）：load config → listen → 初始化 `SseHub` + `Rpc`（sink 指向 hub）→ spawn agent 线程 → 打印 `zpi gui · http://host:port/?token=…` → 等 `/api/health` → 打开浏览器 → accept loop。

**本 issue 暂不做鉴权**（issue #8），但 token 生成与 URL 打印要做，路由要预留校验钩子。

**路由表**（SPEC §4.1）：`/`、`/app.js`、`/app.css`、`/state.js`、`/render.js`、`/markdown.js`、`/api/events`（SSE）、`/api/rpc`（POST → Rpc 入队 → 202）、`/api/health`。静态文件通过 `@embedFile("web/…")` 嵌入，MIME 精确匹配。

**打开浏览器**（SPEC §1.3）：Windows `ShellExecuteW`（extern "shell32"），macOS `open`，Linux `xdg-open`（失败静默）。

## Acceptance Criteria
- [ ] `zpi gui --help` 列出所有参数；`zpi --help` 列出 `gui`
- [ ] 监听默认 `127.0.0.1:0`；终端打印含实际端口与 token 的 URL；`--no-browser` 不打开
- [ ] `GET /api/health` → `200 {"ok":true,"version":"0.1.0","commit":"…"}`（无鉴权）
- [ ] `GET /` → 嵌入的 HTML；`/app.js` → `text/javascript`；`/app.css` → `text/css`；均 `Cache-Control: no-store`
- [ ] 未知路径 404；非 GET/POST 405；`POST /api/rpc` 返回 `202 {"type":"queued","id":…}`，命令进入 Rpc 队列
- [ ] `GET /api/events` 建立 SSE 连接，收到 `retry: 1000\n\n` 初始帧；有事件时 `data:` 帧实时到达（用 curl -N 验证 < 200 ms）
- [ ] 端口被占 → 退出码 1 并提示 `--port 0`
- [ ] Ctrl+C：hub.close → SSE 线程退出 → 进程退出码 0
- [ ] 本 issue 内放一个占位 `index.html`（"GUI 骨架已就绪"），真实 UI 在 issue #11
- [ ] 单元测试：路由 404/405/MIME；`zig build` 与 Windows 交叉编译通过；二进制增量 ≤ 300 KB（占位 HTML 前）

## Dependencies
Issue #6

## Type
backend

## Priority
high

## SPEC Reference
§4.1 Endpoints · §5.1 启动序列 · §5.6 边界 · §2.2 组件

