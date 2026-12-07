# SPEC: zpi 0.2.0 — SseHub 稳定性 + 主题跟随 + PWA

> Technical specification derived from: tasks/prd-0.2.0.md
> Generated: 2026-12-07 | Target branch: main | Base: 40ac0f2

## 1. Summary

### 1.1 What This SPEC Covers
四个独立改动：(1) 修复 SseHub 并发竞态（GUI 流式地基）；(2) `encodeCwd` 改无损 percent-encoding + 存量目录迁移；(3) GUI 读取并应用 pi 主题（只读）；(4) PWA（manifest + service worker 离线壳 + 回合/审批通知）。四者互不依赖，可并行实现。

### 1.2 PRD Reference
- Source: tasks/prd-0.2.0.md
- US: US-001 (SseHub), US-002 (encodeCwd), US-003 (主题), US-004 (PWA 壳), US-005 (通知)
- FR: FR-1..FR-6

### 1.3 Design Decisions Summary
| Decision | Choice | Rationale |
|----------|--------|-----------|
| SseHub 修复策略 | 先诊断后修，公共 API 不动 | ring+gap marker+permit 语义已被前端/e2e 依赖；重构风险大于收益（PRD 6A） |
| 竞态修复位置 | `subscribe` 的 cursor 计算与入列合并为一次持锁 | 现在 cursor=currentSeq（锁#1）与 subs.append（锁#2）之间有窗口，publish 可插入导致 cursor 与 ring 状态不一致 |
| encodeCwd 新规则 | 剥前导 `/` 后，`/` `\` `:` 及 `%` 本身 → `%XX`（大写 hex） | 单射（可逆）；`%` 先转义保证无歧义 |
| 迁移触发 | 每次启动扫描 sessions 子目录，识别旧编码（无 `%` 且含 `-`）则读 header cwd 重命名 | 幂等：新编码含 `%`，二次扫描不匹配；失败保留旧目录 + stderr 警告 |
| 主题序列化 | 后端用现有 `theme.fromJson`/`loadCustomTheme` 解析，`get_state` 返回解析后的 CSS 颜色字符串 | 复用 TUI 同一套解析（含 named color→rgb 解析），前端零解析逻辑 |
| 主题应用时机 | 前端 boot 时 `applyTheme()` 覆盖 CSS 变量；SSE 收到 `theme_changed` 事件时重应用 | 只读方案（2A）：pi 侧换主题后 GUI 刷新即生效；`/themes` 切换时 TUI 已有事件通道可复用 |
| PWA 图标 | 仓库内预生成 192/512 PNG（一次性脚本从 logo SVG 栅格化），`@embedFile` | 运行时不依赖 SVG 栅格化；零构建依赖 |
| SW 缓存策略 | cache-first，版本化缓存名 `zpi-v1`；仅缓存静态资源 | 静态资源内嵌二进制、内容随版本变，SW 自身更新即换缓存版本 |
| 通知降级 | `!('Notification' in window)` 或权限非 granted → 页面内黄条（仅审批等待） | HTTP 远程场景浏览器不发系统通知；黄条复用 lock-banner 样式 |

---

## 2. Architecture

### 2.1 System Context
```
┌─ zpi gui (single binary) ─────────────────────────┐
│  GuiServer ── routes ──┬─ /api/* (rpc/sse/health) │
│                        ├─ / 静态资源 (embed)      │
│                        └─ /manifest.webmanifest   │ [NEW]
│                           /sw.js                  │ [NEW]
│                           /icons/{192,512}.png    │ [NEW]
│  Rpc ── get_state ── theme: ThemeJson             │ [NEW field]
│  SseHub (ring 512, mutex, semaphores)             │ [FIX race]
│  session_store ── encodeCwd (percent) + migrate   │ [FIX]
└───────────────────────────────────────────────────┘
        │ SSE (events incl. theme_changed)
        ▼
  浏览器: app.js (applyTheme / SW 注册 / 通知)
```

### 2.2 Component Design

**A. SseHub（src/gui/sse.zig，修改）**
- `subscribe`：把 cursor 计算与 `subs.append` 合并进同一次持锁（消除窗口）
- `next`：保持"锁内检查 → 解锁 → wait"结构，但 wait 前重新持锁复检一次（double-check），消除"检查与 wait 之间 publish 的 post 被 drainPermits 误吞"的窗口
- 其余（publish/gap marker/removeIo/deinit）不动

**B. encodeCwd + 迁移（src/core/session_store.zig，修改）**
- `encodeCwd`：新规则（见 1.3）
- `migrateLegacyDirs(alloc, io, sessions_dir)`：启动时由 Rpc/GuiServer 初始化路径调用一次
- `headerCwd` 复用现有实现（读会话首行真实 cwd）

**C. 主题（src/ui/theme.zig + src/core/rpc.zig + 前端，修改）**
- theme.zig 新增 `toJson(alloc, *const Theme) ![]u8`：把 Token→Value 序列化为 JSON 对象（仅 GUI 需要的 ~10 个 token），Value.rgb → `"#rrggbb"`，indexed → 内置 16 色 CSS 映射，terminal → 省略（前端用默认）
- rpc.zig：`get_state` 响应加 `"theme":{...}`；加载逻辑 = `cfg.theme_name`（默认 "dark"）→ builtin 或 `loadCustomTheme`
- TUI 的 `/themes` 切换成功后，若 GUI 在线（Rpc 持有 hub 引用），publish `{"type":"theme_changed","name":"..."}` 事件行
- 前端 state.js：`case 'get_state'` 存 `state.theme`；`case 'theme_changed'` 触发重应用；render.js 的 `applyTheme(tokens)` 把 key 映射到 CSS 变量并 `document.documentElement.style.setProperty`

**D. PWA（src/gui/server.zig + web/ 新增）**
- server.zig 路由表加 4 条（manifest/sw/icons）
- `web/manifest.webmanifest`：静态 JSON（name/short_name/display/icons/background_color/theme_color）
- `web/sw.js`：fetch 拦截，静态资源 cache-first；navigate 请求失败回退缓存 index
- `web/icons/192.png`、`512.png`：预生成入库
- app.js：`window.load` 时 `navigator.serviceWorker.register('/sw.js')`（仅 https/localhost）；通知逻辑（见 5.3）

### 2.3 Module Interactions
- 主题流：`get_state`（boot）或 `theme_changed`（SSE）→ `state.theme` → `applyTheme()` → CSS 变量
- PWA 流：SW 只拦静态资源；`/api/*` 与 `/api/events` 直接 passthrough（不缓存、不拦截 SSE）
- 迁移流：进程启动 → `migrateLegacyDirs` → 正常服务（迁移在会话目录首次访问前完成）

### 2.4 File Structure
```
src/gui/sse.zig                  [MODIFY: subscribe/next 锁窗口]
src/core/session_store.zig       [MODIFY: encodeCwd + migrateLegacyDirs]
src/core/rpc.zig                 [MODIFY: get_state.theme + theme_changed publish]
src/ui/theme.zig                 [MODIFY: toJson]
src/gui/server.zig               [MODIFY: 4 条新路由]
src/gui/web/manifest.webmanifest [NEW]
src/gui/web/sw.js                [NEW]
src/gui/web/icons/192.png        [NEW, 预生成]
src/gui/web/icons/512.png        [NEW, 预生成]
src/gui/web/index.html           [MODIFY: manifest link + apple-touch-icon + SW 注册]
src/gui/web/state.js             [MODIFY: theme 字段 + theme_changed case]
src/gui/web/render.js            [MODIFY: applyTheme + 解码回退分支删除]
src/gui/web/app.js               [MODIFY: SW 注册 + 通知]
src/gui/web/app.css              [MODIFY: 通知黄条样式（复用 lock-banner 模式）]
tools/gen_icons.zig 或脚本        [NEW, 一次性: SVG→PNG]
test_sse_concurrent.zig          [NEW: 2000 事件 × 2 订阅者回归]
test_ss_migrate.zig              [NEW: 迁移场景]
test_theme_json.zig              [NEW: toJson 输出]
e2e/theme.spec.mjs               [NEW]
e2e/pwa.spec.mjs                 [NEW]
e2e/projects.spec.mjs            [MODIFY: encodeCwd 同步 + 迁移场景]
```

---

## 3. Data Model

### 3.1 会话目录编码
- 旧：`--{strip leading /, map / \ : → -}--`（有损）
- 新：`--{strip leading /, percent-encode: % → %25, / → %2F, \ → %5C, : → %3A}--`
- 例：`/Users/p/zpi` → `--Users-p-zpi--`（恰好与旧相同，无迁移）；`/a/b` → `--a%2Fb--`（旧为 `--a-b--`）
- 识别旧目录：目录名去 `--` 包围后**不含 `%`** 且**含 `-`**（纯字母数字路径新旧相同，无需迁移）

### 3.2 Theme JSON（get_state.theme）
```json
{"name":"dark","tokens":{"accent":"#a798d7","text":"#dee0e1","bg":"#0f1113",
 "userMessageBg":"#213b49","border":"#5fa8cc","success":"#68b78d",
 "error":"#ea7f81","warning":"#cd9a22","muted":"#9da5a9","dim":"#7e888e"}}
```
- token 集（10 个，与现有 CSS 变量一一对应）：accent, text, bg, userMessageBg, border, success, error, warning, muted, dim
- theme.zig 的 Token enum 里 `bg` 不存在 → GUI 从主题 `appearance` + 现有默认推导（dark→#0f1113, light→#f5f5f5）；这是唯一需要硬编码的映射
- 缺失 token 不出现在 JSON 里，前端保留默认

### 3.3 迁移数据流
无新存储。目录重命名（`std.Io.Dir.rename`）+ 内容不动。

---

## 4. API Design

### 4.1 新端点（GuiServer 静态路由）
| Path | MIME | 说明 |
|------|------|------|
| /manifest.webmanifest | application/manifest+json | PWA manifest |
| /sw.js | application/javascript | service worker |
| /icons/192.png, /icons/512.png | image/png | 图标 |

均走现有静态路由机制（embed + no-store 头不变——SW 自己负责缓存）。

### 4.2 get_state 扩展
现有响应加一个字段：`"theme":{...}`（见 3.2）。加载失败（文件损坏等）→ 字段省略，前端用默认。

### 4.3 新 SSE 事件
`{"type":"theme_changed","name":"<theme-name>"}` — 仅 TUI 切换主题时发（GUI 只读，自己不发）。前端收到后重新拉 `get_state` 拿完整 tokens（不内联 tokens，避免事件膨胀）。

### 4.4 Breaking Changes
- 无。encodeCwd 变化对外不可见（目录名是内部实现），迁移自动完成。

---

## 5. Business Logic

### 5.1 SseHub 修复
1. `subscribe`：单次持锁内完成 `cursor = self.seq`（或 last_event_id+1）+ `subs.append`
2. `next` 等待路径：`waitTimeout` 返回后（无论 timeout 还是 permit）回到循环顶部重新持锁检查——现有结构已如此；额外保证 `drainPermits` 只在**已取走一个 entry 后**执行（现有行为），且 drain 后循环顶部复检 ring（现有行为）→ 诊断若 race 在别处（如 `removeIo` 与 `next` 并发），按诊断结果修，原则：任何"检查-行动"跨锁窗口都合并或 double-check
3. 验收测试先行：`test_sse_concurrent.zig` 先写（2 订阅者 + 1 发布方 × 2000 事件，断言 seq 严格递增、无重复、全部收齐），复现 flake 后修复，20 连跑 0 失败

### 5.2 迁移算法
```
for each dir in sessions_dir:
    name = strip "--" wrappers; skip if absent
    if name contains '%': continue          # 已是新编码
    if name contains no '-': continue       # 新旧相同
    cwds = { headerCwd(f) for f in dir/*.jsonl }
    if cwds.size == 1:
        rename(dir, "--" + encodeCwd(new, the_cwd) + "--")
    else:
        stderr warn; leave as-is             # 无法确定，保守不动
```
- 重命名目标已存在 → 跳过该目录 + warn（幂等保护）
- 整个迁移包在 `catch` 里：任何失败不影响启动

### 5.3 通知逻辑（app.js）
```
on agent_end:
  if !document.hidden: return
  if !notifOk(): showBanner("回合完成"); return
  new Notification("zpi 回合完成", { body: lastAssistantText.slice(0,80), icon: '/icons/192.png' })
on approval pending (state 进入等待审批):
  if !document.hidden: return
  if !notifOk(): showBanner("等待审批: " + toolName); return
  new Notification("zpi 等待审批: " + toolName, { icon: '/icons/192.png' })
notifOk() = 'Notification' in window && Notification.permission === 'granted'
权限请求时机：用户第一次点发送时 Notification.requestPermission()（仅一次）
同一回合去重：state 里记 lastNotifiedTurnId
```

### 5.4 SW 逻辑
```
install: cache.addAll(['/', '/app.css', '/app.js', '/state.js', '/render.js',
                        '/markdown.js', '/manifest.webmanifest', '/icons/192.png'])
fetch:
  if url.pathname starts with '/api/': return (passthrough)
  if request.mode === 'navigate':
    return caches.match('/') || fetch(request)   # 离线回退壳
  cached = await caches.match(request)
  return cached || fetch(request).then(r => { clone 入缓存; return r })
activate: 删除非 zpi-v1 的旧缓存
```

### 5.5 Edge Cases
- 主题文件损坏：get_state 省略 theme 字段，GUI 默认色 + 不报错
- 自定义主题缺 token：JSON 里省略该 key，前端保留默认（不白屏）
- 迁移时目录正被其他进程写（罕见）：rename 失败 → warn + 跳过，下次启动重试
- SW 在 HTTP 非 localhost：不注册（浏览器限制），通知走黄条，离线壳不可用（可接受）
- 通知权限被拒：`notifOk()` 永久 false，不再请求、不再弹黄条之外的东西
- 192/512 图标缺失（构建异常）：manifest 仍有效，浏览器用默认图标

---

## 6. Error Handling

| 场景 | 行为 |
|------|------|
| 迁移 rename 失败 | stderr warn，保留旧目录，启动继续 |
| 主题解析失败 | get_state 省略 theme，前端默认 |
| SW 注册失败 | console.warn，功能降级（无离线壳） |
| Notification 构造抛错 | try/catch 静默 |
| SseHub mutex 失败 | 现有行为（return .closed / 丢弃 publish）不变 |

---

## 7. Security
- 无新攻击面：manifest/sw/icons 是静态只读资源；token 鉴权机制不变（SW 不碰 /api）
- SW 缓存的 index.html 内含 token 吗？——不含，token 在 URL query/localStorage，SW 只缓存资源本体

## 8. Performance
- 主题解析仅 boot 一次（~ms 级 JSON）
- 迁移扫描：sessions 子目录数 ~ 项目数（<100），headerCwd 每目录读一次 64KB，可忽略
- SW 缓存命中后首屏零网络（移动端弱网体验提升）

---

## 9. Testing Strategy

### 9.1 Unit（zig test）
- `test_sse_concurrent.zig`：2 订阅者 + 1 发布方 × 2000 事件；断言每订阅者 seq 从 0 严格递增收齐 2000 条；另加 subscribe/publish 交错（每 10 条 publish 插一次 subscribe/unsubscribe）
- `test_ss_migrate.zig`：临时目录造 3 种旧目录（可迁移/多 cwd 冲突/目标已存在）+ 1 个新编码目录 → 断言迁移结果与幂等
- `test_theme_json.zig`：builtin dark 的 toJson 输出含 10 个 token 且为合法 `#hex`；缺 token 的自定义主题 JSON 输出省略对应 key

### 9.2 E2E（Playwright，现有模式：自启 zpi + 真实静态代理）
- `e2e/theme.spec.mjs`：测试 agent dir 写自定义主题（accent 用特殊色如 `#123456`）→ boot → 断言 `getComputedStyle(document.documentElement).getPropertyValue('--accent')` 解析为 rgb(18,52,86)
- `e2e/pwa.spec.mjs`：
  - manifest 200 + JSON 含 icons
  - sw.js 200 + 含 `cache`
  - `context.setOffline(true)` 刷新 → 页面壳可见（logo + 连接中）
  - mock Notification：`page.addInitScript` 替换 `window.Notification` 记录调用 → mock provider 触发 agent_end（页面 `document.hidden=true` 模拟）→ 断言调用参数含 "回合完成"
  - 审批挂起 → 断言 "等待审批"
- `e2e/projects.spec.mjs`：seed 的 encodeCwd 同步为新规则；加一个旧编码目录场景断言启动后被迁移（目录名变化 + 会话仍可见）

### 9.3 Acceptance Mapping
| US | Test | Type |
|----|------|------|
| US-001 | test_sse_concurrent + 现有 SseHub tests 20 连跑 | unit |
| US-002 | test_ss_migrate + projects.spec 迁移场景 | unit+e2e |
| US-003 | test_theme_json + theme.spec | unit+e2e |
| US-004 | pwa.spec（manifest/sw/offline） | e2e |
| US-005 | pwa.spec（Notification mock） | e2e |

---

## 10. Implementation Plan

### 10.1 Phases（graph 分波）
- **Wave 1（并行，互不依赖）**：
  - node-1: SseHub 修复（US-001）
  - node-2: encodeCwd + 迁移（US-002）
  - node-3: 主题后端（US-003 后端：theme.toJson + get_state + theme_changed）
- **Wave 2（依赖 Wave 1）**：
  - node-4: 主题前端（依赖 node-3 的 get_state.theme）
  - node-5: PWA 壳（manifest/sw/icons/SW 注册）
  - node-6: 通知（依赖 node-5 的 icons + 独立逻辑）
- **Wave 3**：fan-in + 全量回归（1024+ zig tests、11 e2e、8 平台构建）+ 0.2.0 发布

### 10.2 Issue Mapping
| Issue | SPEC 章节 | US | Depends On |
|-------|-----------|-----|-----------|
| #17 SseHub 竞态 | 2.2A, 5.1, 9.1 | US-001 | — |
| #18 encodeCwd 无损 + 迁移 | 2.2B, 3.1, 5.2 | US-002 | — |
| #19 主题后端 | 2.2C, 3.2, 4.2, 4.3 | US-003 | — |
| #20 主题前端 | 2.2C, 5.1(applyTheme) | US-003 | #19 |
| #21 PWA 壳 | 2.2D, 4.1, 5.4 | US-004 | — |
| #22 通知 | 5.3 | US-005 | #21 |
| #23 fan-in + 发布 | 10.1 Wave 3 | all | #17-#22 |

### 10.3 Incremental Delivery
每个 node 独立可合入（无 feature flag 需求——都是纯增强/修复）。0.2.0 tag 在 Wave 3 全绿后打。

---

## 11. Open Questions & Risks

### 11.1 Unresolved
- 无（PRD open questions 已按倾向定：HTTP 场景黄条降级；theme 格式按 pi 1.7.0 冻结）

### 11.2 Technical Risks
| Risk | Impact | Mitigation |
|------|--------|-----------|
| SseHub race 诊断方向错（实际在 Semaphore 实现层） | 修复无效 | 测试先行复现；若 std.Io.Semaphore 层有问题，退路是 subscriber 用"锁内 seq 快照 + 条件轮询"替代 semaphore（API 不变） |
| pi theme 的 named color（"violet"）解析覆盖不全 | 部分主题色不对 | 复用 theme.zig 现有解析（TUI 已验证），toJson 只输出解析成功的 |
| SW 缓存旧 index 导致升级后用户看到旧 UI | 体验回退 | SW 版本随二进制版本：sw.js 内嵌 build_info.version，activate 时版本不同即清缓存 |
| 迁移误判（旧目录名恰好含 %） | 跳过迁移（保守） | 接受：含 % 的旧目录名概率≈0，且保留旧名不影响功能 |

### 11.3 Assumptions
- `std.Io.Dir.rename` 在 macOS/Linux/Windows 均可用（同文件系统内）
- pi 1.7.0 themes JSON 的 colors 字段名稳定（已对 `dark-mine.json` 实例验证）
- 浏览器 PWA 安装要求：Chrome/Edge/Safari(iOS 16.4+ "添加到主屏幕" 不需要 manifest)——manifest 主要服务 Android/桌面
