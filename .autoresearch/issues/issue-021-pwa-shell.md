# #21: PWA 壳——manifest + SW + 图标

## Description
把 GUI 变成可安装的 PWA：manifest + service worker 离线壳 + 图标。

设计（SPEC 2.2D / 4.1 / 5.4）：
- `server.zig` 静态路由表加 4 条：`/manifest.webmanifest`、`/sw.js`、`/icons/192.png`、`/icons/512.png`（均 embed，no-store 头不变——缓存由 SW 负责）
- `web/manifest.webmanifest`：name=zpi、short_name=zpi、display=standalone、start_url=/、background_color/theme_color 跟随默认深色、icons（192/512 PNG）
- `web/sw.js`：
  - install: cache.addAll 全部静态资源（含 index/css/js/manifest/icons）
  - fetch: `/api/*` 直接 passthrough（不缓存不拦截 SSE）；navigate 请求失败回退缓存 index（离线壳）；其余静态 cache-first
  - activate: 删除非当前版本的旧缓存；SW 内嵌 build_info.version，版本不同即清缓存（升级后看到新 UI）
- 图标：一次性脚本从新 logo SVG 生成 192/512 PNG 后 `@embedFile`（运行时零依赖，PNG 入库）
- `index.html`：`<link rel="manifest">` + apple-touch-icon + `window.load` 时 `navigator.serviceWorker.register('/sw.js')`（仅 https 或 localhost，HTTP 远程场景静默跳过）

## Acceptance Criteria
- [ ] `/manifest.webmanifest` 200 + 合法 JSON 含 192/512 icons
- [ ] `/sw.js` 200 + 含 cache 逻辑
- [ ] `/icons/192.png` `/icons/512.png` 200 + 有效 PNG
- [ ] e2e `pwa.spec.mjs`：`context.setOffline(true)` 刷新 → 页面壳可见（logo + 连接中状态）
- [ ] 浏览器验证：Chrome"添加到主屏幕"图标正确、standalone 无地址栏（手动）
- [ ] HTTP 非 localhost 场景 SW 不注册、不报错（手动或 e2e）
- [ ] 现有 9 个 e2e spec 全绿
- [ ] `zig build` 通过

## Dependencies
无

## Type
fullstack

## Priority
medium

## SPEC Reference
tasks/spec-0.2.0.md §2.2D, §4.1, §5.4, §9.2
