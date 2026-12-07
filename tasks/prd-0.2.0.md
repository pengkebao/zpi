# PRD: zpi 0.2.0 — 稳定性 + 主题 + PWA

## Introduction

0.1.1 完成了 GUI 从零到可用（项目分组、变更审查、审批接管、@引用/图片、移动端）。0.2.0 收窄为三件事：

1. **修掉已知的 SseHub 竞态**——GUI 流式渲染的地基，远程/多人场景下必须稳
2. **主题跟随 pi**——终端和网页视觉一致，读同一套 `~/.pi/agent/` 主题
3. **PWA**——手机端一键安装 + 回合完成/审批待办的桌面通知，把"手机远程操控"这条线闭环

外加一个小修复：**encodeCwd 改无损编码**（现在 `/` `\` `:` 都编码成 `-`，`/a/b` 和 `/a-b` 会撞目录，前端还得靠"解码回退"补丁显示 cwd）。

目标：0.2.0 是一个"敢把 GUI 暴露到局域网/远程"的版本。

## Goals

- SseHub 并发订阅/发布不再偶发丢事件（现有 flaky 测试 20 连跑 0 失败）
- GUI 自动应用 pi 当前主题（accent / bg / userMessageBg 等），换 pi 主题后刷新 GUI 即生效
- GUI 可安装为 PWA：手机"添加到主屏幕"后有独立图标、全屏、断网能打开壳
- agent 完成回合或等待审批时，浏览器弹系统通知（即使页面在后台/手机锁屏）
- 会话目录编码无损：任意两个不同 cwd 编码后不同；存量目录自动迁移

## User Stories

### US-001: SseHub 竞态修复
**Description:** As a GUI user, I want 流式事件在并发场景下不丢失、不重复, so that 远程/多标签页使用时渲染稳定。

**Acceptance Criteria:**
- [ ] `test_gui_server` 的 SseHub 并发测试连续 20 次运行 0 失败（当前 ~1/5 偶发）
- [ ] 新增回归测试：2 个订阅者 + 发布方并发跑 1000 条事件，每个订阅者收到的 seq 严格递增、无重复、gap marker 正确
- [ ] 现有 9 个 e2e spec 全绿
- [ ] 不改变 SseHub 的公共 API（ring buffer + gap marker + permit 唤醒机制保留，只修 race）

### US-002: encodeCwd 无损编码 + 存量迁移
**Description:** As a user, I want 会话目录编码不丢失路径信息, so that 不同项目不会撞目录、侧边栏 cwd 显示不需要解码回退。

**Acceptance Criteria:**
- [ ] 新编码规则：`/` `\` `:` → percent-encoding（`%2F` 等），其余字符保留；任意两个不同绝对路径编码后不同（有单元测试证明）
- [ ] 启动时扫描 sessions 目录：发现旧编码目录（含 `--` 包围且含 `-` 但无 `%`）时，读各会话文件 header 里的真实 cwd，重命名为新编码目录；同目录多个会话 cwd 不一致时保留旧名并在 stderr 警告
- [ ] 迁移幂等：二次启动不重复迁移
- [ ] 前端 `#cwd` 行的"解码回退"分支删除（真实 cwd 总能从项目列表解析）
- [ ] e2e `projects.spec.mjs` 全绿（seed 的 encodeCwd 同步更新）

### US-003: GUI 读取并应用 pi 主题
**Description:** As a user, I want GUI 自动使用我在 pi 里选的主题, so that 终端和网页视觉一致，不用单独配置。

**Acceptance Criteria:**
- [ ] `get_state` 响应新增 `theme` 字段：读 `~/.pi/agent/settings.json` 的 `theme` 键 → 查 `themes/` 目录（内置主题名 + 用户自定义文件），返回主题 JSON（color tokens）
- [ ] GUI 启动时用主题 tokens 覆盖 CSS 变量（`--accent` `--bg` `--text` `--user-bg` `--line` `--ok` `--err` `--warn` 等），未配置时用现有默认深色主题
- [ ] pi 主题里缺失的 token 用默认值补齐（不白屏）
- [ ] e2e：写一个自定义主题 JSON 到测试 agent dir → 启动 GUI → 断言 `--accent` 计算值等于主题里的值
- [ ] 浏览器验证：切换 pi 主题后刷新 GUI，配色跟随

### US-004: PWA manifest + 离线壳
**Description:** As a mobile user, I want 把 zpi GUI 安装到手机主屏幕, so that 它有独立图标、全屏运行、断网能打开（重新联网后恢复）。

**Acceptance Criteria:**
- [ ] `/manifest.webmanifest` 端点：name= zpi、icons（从新 logo SVG 生成 192/512 PNG，内嵌二进制）、display=standalone、background_color/theme_color 跟随主题
- [ ] `index.html` 加 `<link rel="manifest">` 和 apple-touch-icon
- [ ] service worker：cache-first 缓存全部静态资源（index/css/js/manifest/icons），导航请求离线时回退到缓存的 index.html；SSE 和 API 请求不缓存
- [ ] 断网打开已访问过的 GUI：页面壳 + logo + "连接中…" 状态可见（e2e 用 Playwright `context.setOffline(true)` 断言）
- [ ] 浏览器验证：Chrome/手机"添加到主屏幕"后图标正确、standalone 无地址栏

### US-005: 回合完成 / 审批待办通知
**Description:** As a remote user, I want agent 完成回合或等待审批时浏览器弹通知, so that 手机锁屏/切到别的 App 也能及时知道。

**Acceptance Criteria:**
- [ ] 首次发送消息时请求 `Notification.permission`（用户拒绝则静默降级，不再询问）
- [ ] agent_end 且页面 `document.hidden` 时弹通知："zpi 回合完成" + 助手最后一条消息前 80 字符；点击通知聚焦页面
- [ ] 审批待办（工具等待确认）且页面 hidden 时弹通知："zpi 等待审批：<工具名>"
- [ ] 流式过程中不弹（只在回合结束/等待审批时弹），同一回合最多一条完成通知
- [ ] e2e：mock provider 触发 agent_end + 审批挂起，`page.evaluate` mock Notification 断言调用参数
- [ ] 不支持 Notification API 的环境（旧 Safari 等）不报错、功能静默关闭

## Functional Requirements

- FR-1: SseHub 在并发 subscribe/publish/close 下保证每个订阅者收到的事件 seq 严格递增、无重复
- FR-2: 会话目录编码对任意两个不同 cwd 是单射（injective）
- FR-3: 启动时对旧编码会话目录做一次性无损迁移，迁移失败不影响启动（保留旧目录 + 警告）
- FR-4: GUI 的 CSS 主题变量可由 pi 主题 JSON 驱动，缺失 token 回退默认值
- FR-5: GUI 提供 PWA manifest 与离线可用的静态资源缓存
- FR-6: 页面不可见时，回合结束与审批等待各触发至多一条系统通知；权限被拒则永久静默

## Non-Goals（0.3 再做）

- 会话操作三件套（fork / undo / export GUI 版）
- GUI 内切换主题（写回 pi settings）——本版本只读
- Homebrew tap
- CI 全自动 release（打 tag 自动发版）——本版本 CI 只跑测试矩阵，发布仍手动
- 多会话并行（agent 池化）
- TLS 内置（远程走外部反代，nginx/Caddy 终结 TLS）
- Windows 32 位支持（维持 0.1.1 的决定）

## Design Considerations

- 主题映射表集中在前端一个 `applyTheme(tokens)` 函数：pi theme JSON key → CSS 变量名，缺 key 不动（保留默认）
- 通知文案中文，与现有 UX 一致；点击通知用 `window.focus()` + 滚动到未读区
- service worker 版本化（`zpi-cache-v1`），静态资源文件名不变时用 cache-first，升级时 SW 更新后自动切版本
- 图标 PNG 用一次性脚本从 logo SVG 生成后 `@embedFile`（不在运行时依赖 SVG 栅格化）

## Technical Considerations

- SseHub race 修复不动公共 API：现有 `subscribe/next/post/gap_marker` 语义保持，e2e 与前端零改动
- 主题 JSON 格式以 pi 1.7.0 的 themes 为准（`~/.pi/agent/themes/*.json` + settings.json 的 `theme` 键）；内置主题名（如 `dark` `light`）要能解析
- PWA 在 `zpi gui` 的现有静态路由表加 `/manifest.webmanifest`、`/sw.js`、`/icons/192.png`、`/icons/512.png`；SW 注册仅在 `https://` 或 `localhost` 生效（浏览器限制），HTTP 远程场景通知降级为页面内 banner（审批等待时顶部黄条）
- 迁移逻辑放 `session_store.zig` 启动路径，`zig test` 覆盖（临时目录造旧编码场景）

## Success Metrics

- SseHub 并发测试 20 连跑 0 失败
- 9 + 新增 e2e spec 全绿；1024+ zig tests 全绿；8 平台构建通过
- 手机实测：安装 PWA → 断网开壳 → 锁屏收到"回合完成"通知（用户验收）
- 换 pi 主题后 GUI 刷新即换色（用户验收）

## Open Questions

- 通知在 HTTP（非 localhost）远程场景的降级形态：页面内 banner 是否够用？（倾向够，HTTPS 场景才有系统通知）
- pi 未来若改 themes 格式，映射表是否需要兼容层？（倾向按 1.7.0 冻结，破了再修）
