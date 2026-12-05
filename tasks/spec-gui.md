# SPEC: zpi GUI —— 本地服务 + 网页界面（含老终端降级）

> Technical specification derived from: `tasks/prd-gui.md`
> Generated: 2026-12-04 | Target branch: `main` | Commit: `baba40b` (zpi v0.1.0)

## 1. Summary

### 1.1 What This SPEC Covers

为 zpi 增加第三个前端：`zpi gui` 启动一个嵌入二进制的 HTTP 服务（`std.http.Server`），浏览器呈现 Codex 风格三栏界面。后端复用现有 `--mode rpc` 的命令处理与 K1 事件流，只替换传输层（stdio → HTTP POST + SSE 广播）。同时交付阶段 0 的三项老终端缓解：`zpi doctor`、TUI regular（inline）模式自动启用、Windows 控制台 UTF-8/VT（已存在，补降级与可观测性）。

### 1.2 PRD Reference

- Source: `tasks/prd-gui.md`
- User Stories covered: US-001 … US-015（全部）
- Functional Requirements covered: FR-1 … FR-17（全部）

### 1.3 Design Decisions Summary

| Decision | Choice | Rationale |
|---|---|---|
| 连接模型 | thread-per-connection；SSE 线程阻塞在条件变量 | `std.http.Server` 是单连接同步 API；本机连接数 < 20，线程开销可忽略 |
| 后端复用 | `Rpc` 结构体加 `Sink` 抽象，GUI 注入 SSE 广播 sink | 复用 1045 行已验证的命令处理；stdio/HTTP 只在出口分叉 |
| 事件源 | `Session.json_out: ?File` → `JsonSink`（函数指针 + ctx） | 当前 agent 硬编码写文件；GUI 需要 1→N 扇出 |
| 会话锁 | 锁文件 `<session>.lock` + pid + 进程存在性检查 | 跨平台统一；与 PRD 一致；死进程自动失效 |
| 打开浏览器 | `ShellExecuteW`（Windows）/ `open` / `xdg-open` | token 在 URL 中，`cmd /c start` 会截断 `&` |
| 传输安全 | Bearer token（Cookie 优先，`Authorization` 备用）+ Host/Origin 校验 | 防 DNS rebinding 与跨站；远程模式必须 HTTPS 或显式确认 |
| 前端 | 原生 ES Modules，单 reducer，按块粒度 DOM 更新 | 零构建；与官网同一约束 |
| 嵌入 | `@embedFile` 逐文件，路由表硬编码 | 无资源管线；二进制增量可控 |
| 远程 token 传递 | 首次 `?token=` → Set-Cookie（HttpOnly, SameSite=Strict）→ 303 重定向去 URL | URL 不留 token（历史/日志/Referer） |
| 审批模式 | 服务端拦截：GUI sink 发 `approval_required`，工具执行挂起直到 `approve`/`deny` | 服务端强制，不信任前端 |

---

## 2. Architecture

### 2.1 System Context

```
                    ┌──────────────────────────────────────────┐
                    │ zpi 进程                                  │
  browser ◄─HTTP/SSE│  ┌──────────┐  jobs   ┌──────────────┐   │
  (UI)  ──POST─────►│  │ GuiServer│ ──────► │ Rpc (core)   │   │
                    │  │ thread-  │  events │ agent thread │   │
                    │  │ per-conn │ ◄────── │ Session      │   │
                    │  └──────────┘  Sink   └──────────────┘   │
                    │       ▲ lock                 ▲ lock       │
                    └───────┼──────────────────────┼───────────┘
                            │                      │
   ~/.pi/agent/sessions/<cwd>/<id>.jsonl  <id>.lock  (shared with TUI)
```

三个前端（TUI / stdio RPC / GUI）共用 `agent.Session`、`session_store`、`config`，通过锁文件互斥写同一会话。

### 2.2 Component Design

| 组件 | 文件 | 职责 | 边界 |
|---|---|---|---|
| `GuiServer` | `src/gui/server.zig` [NEW] | 监听、accept 循环、连接线程、路由、Host/Origin/token 校验、静态文件 | 不认识 agent；只做 HTTP 与鉴权 |
| `SseHub` | `src/gui/sse.zig` [NEW] | 订阅者注册、事件广播（带 seq）、Last-Event-ID 回放、15 s ping | 纯内存；不知道传输细节 |
| `JsonSink` | `src/core/agent.zig` [MODIFY] | 替换 `json_out: ?File`：`ctx + fn(ctx, line)` | agent 核心变更最小化 |
| `Rpc.Sink` | `src/core/rpc.zig` [MODIFY] | `emit` 走 sink；stdio sink 保持原行为 | 协议语义零变化 |
| `SessionLock` | `src/core/session_lock.zig` [NEW] | acquire / release / isStale / takeover | 仅锁文件；不知道前端类型 |
| `TerminalProbe` | `src/ui/terminal_probe.zig` [NEW] | 探测终端能力，产出 `Report`；`doctor` 与 TUI 自动降级共用 | 只读环境，不改终端 |
| `web/` | `src/gui/web/*.html,*.css,*.js` [NEW] | 前端；`@embedFile` 嵌入 | 无外部依赖 |
| `zpi doctor` | `main.zig` [MODIFY] | 子命令：打印 `TerminalProbe.Report` | — |
| TUI 自动降级 | `src/ui/tui.zig`, `src/core/config.zig` [MODIFY] | `tui_mode = .auto`（新默认）：conhost → regular | 不改变显式 `regular`/`fullscreen` |

### 2.3 Module Interactions

**一次对话的时序**

```
Browser            GuiServer          SseHub            Rpc/agent         Session
   │ POST /api/rpc  │                  │                  │                │
   │ {prompt,"hi"}  │                  │                  │                │
   ├───────────────►│ auth ✓ ──────────┼─────────────────►│ enqueue job    │
   │ 202 {id}       │                  │                  │ lock? ✓        │
   │◄───────────────┤                  │                  ├── turn ───────►│
   │                │                  │ ◄ jsonEvent(line)│                │
   │  event: agent_start               │ seq=41           │                │
   │◄───────────────┼──────────────────┤                  │                │
   │  event: text_delta …              │ seq=42..         │                │
   │◄───────────────┼──────────────────┤                  │                │
   │  event: response{id,prompt}        │ seq=N            │                │
   │◄───────────────┼──────────────────┤                  │                │
```

**事件流（单向）**：`agent.Session.jsonEvent()` → `JsonSink.write(line)` → `Rpc` 分支：stdio → `stdout`；GUI → `SseHub.publish(line)` → 每个订阅者线程的条件变量唤醒 → `data: {"seq":N,"event":<line>}\n\n`。

**锁的时序**：`GuiServer` 在 `switch_session` / 首次 `prompt` 前调用 `SessionLock.acquire`；失败则 RPC 返回 `success:false, error:"locked", data:{holder:"tui",pid:1234}`，前端进入只读态。

### 2.4 File Structure

```
main.zig                                  [MODIFY] `gui` 子命令、`doctor` 子命令
build.zig                                 [MODIFY] 嵌入 web/ 的模块声明（无需步骤，@embedFile 自动）
src/core/agent.zig                        [MODIFY] JsonSink 替代 json_out
src/core/rpc.zig                          [MODIFY] Sink 接口 + stdio 实现；锁检查钩子
src/core/session_lock.zig                 [NEW]
src/core/config.zig                       [MODIFY] TuiMode.auto；gui 节
src/gui/server.zig                        [NEW]
src/gui/sse.zig                           [NEW]
src/gui/auth.zig                          [NEW] token 生成/校验、Host/Origin
src/gui/approval.zig                      [NEW] 审批队列
src/gui/browser.zig                       [NEW] 打开浏览器（三平台）
src/gui/embed.zig                         [NEW] @embedFile 表 + MIME
src/gui/web/index.html                    [NEW]
src/gui/web/app.css                       [NEW]
src/gui/web/app.js                        [NEW] 入口 + 连接
src/gui/web/state.js                      [NEW] reducer
src/gui/web/render.js                     [NEW] DOM 更新
src/gui/web/markdown.js                   [NEW] 极简 markdown
src/ui/terminal_probe.zig                 [NEW]
src/ui/tui.zig                            [MODIFY] tui_mode=.auto 解析
src/ui/terminal.zig                       [MODIFY] 暴露 vt_state / cp 结果供 probe 读取
test_gui_server.zig                       [NEW] Host/token/404/MIME
test_sse.zig                              [NEW] 订阅/广播/回放
test_lock.zig                             [NEW] 锁四态
test_probe.zig                            [NEW] 终端探测
tests/e2e/gui.spec.mjs                    [NEW] Playwright（mock provider）
docs/remote.md                            [NEW] nginx 反代片段
```

---

## 3. Data Model

### 3.1 锁文件

路径：与 session jsonl 同目录，`<session-id>.lock`（即 `~/.pi/agent/sessions/--<cwd>--/<id>.lock`）。

```
{"pid":12345,"frontend":"gui","host":"dev-mac","acquired_at":"2026-12-04T08:00:00Z","takenover":false}
```

| 字段 | 类型 | 说明 |
|---|---|---|
| pid | int | 持有者进程 |
| frontend | `"tui" \| "rpc" \| "gui"` | 用于提示文案 |
| acquired_at | ISO 8601 | 显示"已被占用 N 分钟" |
| takeover_generation | int | 每次接管 +1；旧持有者写入前检查此值，不一致则自己降级为只读 |

### 3.2 内存状态（SseHub）

```zig
pub const SseHub = struct {
    subscribers: ArrayList(*Subscriber),     // 每个一个条件变量
    ring: [512]Entry,                        // 最近 512 条事件，供 Last-Event-ID 回放
    seq: atomic(u64),
    mutex,                                   // 保护 subscribers 与 ring
}
Entry = { seq: u64, line: []u8 (owned) }
Subscriber = { conn_id, writer: *BodyWriter, cv, pending: ArrayList(Entry), dead: bool }
```

### 3.3 配置新增（`~/.pi/agent/settings.json`）

```json
{
  "gui": { "port": 0, "browser": true, "approvalMode": false, "allowOrigin": [] },
  "tuiMode": "auto"                          
}
```

`tuiMode` 原有值 `regular` / `fullscreen` 保留，新增 `auto`（默认）。老用户配置文件不写此键 → `auto`。

### 3.4 Migration Plan

- 无破坏性变更：`tuiMode` 缺省值从 `fullscreen` 变为 `auto`；`auto` 在非 conhost 环境下解析为 `fullscreen`，行为不变。
- `json_out` 字段替换为 `json_sink`：`--mode json` 与 rpc 路径在 main.zig 内同步改，无外部消费者。
- 锁文件为新增文件，TUI 未升级时不加锁；升级后的 GUI 遇到无锁文件会话视为空闲（可接受：旧 TUI 正在用的会话极少数情况会被双写，概率与影响有限，记入风险）。

---

## 4. API Design

### 4.1 Endpoints

| Method | Path | Description | Auth | Request | Response |
|---|---|---|---|---|---|
| GET | `/` | 页面 | token（Cookie 或 `?token=`） | — | `text/html` 200；`?token=` 时 303 → `/` + Set-Cookie |
| GET | `/app.js` `/app.css` `/state.js` … | 静态资源 | Cookie | — | 对应 MIME，`Cache-Control: no-store` |
| GET | `/api/events` | SSE 事件流 | Cookie | `Last-Event-ID` 头可选 | `text/event-stream`，chunked |
| POST | `/api/rpc` | 执行 RPC 命令 | Cookie | `{"type":"prompt","id":"c1","message":"hi"}` | `202 {"type":"queued","id":"c1"}`；结果异步经 SSE `response` 事件 |
| POST | `/api/approve` | 审批决定 | Cookie | `{"callId":"…","allow":true}` | `200 {}` |
| GET | `/api/health` | 存活探测（浏览器自动打开前用） | **无** | — | `200 {"ok":true,"version":"0.1.0"}` |
| GET | `/api/terminal-report` | doctor 报告（设置页显示） | Cookie | — | `200 Report JSON` |

> 为什么 `POST /api/rpc` 返回 202 而非命令结果：RPC 命令在 agent 线程顺序执行，`prompt` 会跑完整轮（分钟级）；结果与事件统一走 SSE，前端只需要一条时间线。

### 4.2 Request/Response Schemas

**RPC 请求**（与 stdio 同构）：

```json
{"type":"prompt","id":"c1","message":"看看 README 有没有错别字"}
{"type":"set_model","id":"c2","modelId":"GLM/glm-5.3-flash"}
{"type":"switch_session","id":"c3","sessionPath":"…"}
```

**SSE 事件信封**：

```
id: 41
event: message
data: {"seq":41,"event":{"type":"agent_start"}}

```

`event` 字段内容 = K1 json-event 或 RPC response 原样（`{"type":"response","id":"c1","command":"prompt","success":true}`）。新增两种 GUI 专属事件：

```json
{"type":"approval_required","callId":"tc_1","name":"bash","argsJson":"{\"command\":\"rm -rf build\"}"}
{"type":"lock_state","sessionId":"…","state":"acquired|locked|lost","holder":{"frontend":"tui","pid":123}}
```

**`/api/health`**：

```json
{"ok":true,"version":"0.1.0","commit":"12418df"}
```

**Terminal Report**（`zpi doctor` 与设置页共用）：

```json
{"terminal":"conhost|windows-terminal|apple-terminal|iterm|vscode|tmux|screen|linux-console|xterm-like|unknown",
 "color":"truecolor|256|16","utf8":true,"vt":true,"altScreen":false,
 "cjkWidth":"calibrated|default","degradations":["inline-mode","256-color"],"suggestion":"zpi gui"}
```

### 4.3 Error Responses

| HTTP | 条件 | Body |
|---|---|---|
| 401 | 无 token / token 错误 | `{"error":"unauthorized"}` |
| 403 | Host 不匹配；远程模式 Origin 不在白名单 | `{"error":"forbidden"}` |
| 404 | 未知路径 | `{"error":"not_found"}` |
| 405 | 非 GET/POST | `{"error":"method_not_allowed"}` |
| 413 | 请求体 > 1 MiB | `{"error":"too_large"}` |
| 503 | agent 未就绪（启动早期） | `{"error":"not_ready"}` |

RPC 级错误走 SSE `response` 事件 `success:false`（与 stdio 一致），新增错误码：`locked`、`not_ready`、`approval_denied`（工具结果）。

### 4.4 Breaking Changes

无。stdio RPC 协议字节级不变（`Sink` 的 stdio 实现输出与原先完全一致，用现有 test_rpc 回归）。

---

## 5. Business Logic

### 5.1 启动序列（`zpi gui`）

```
1. parse args（--port, --host, --no-browser, --allow-origin, --ask-origin）
2. cfg = load；report = TerminalProbe.probe()
3. token = random(16 bytes) → hex
4. listener = net.Address.listen(host, port)   // host 默认 127.0.0.1
5. hub = SseHub.init；rpc = Rpc.init(…, sink = hub.sink())
6. spawn agent thread（Rpc.run 的作业循环）
7. print("zpi gui · http://host:port/?token=…") ；远程非 HTTPS → 打印警告
8. if browser: 等 /api/health 200（≤ 2 s 轮询）→ openBrowser(url)
9. accept loop：每连接 spawn 线程 handleConn；Ctrl+C → hub.close() → 各 SSE 线程退出 → join → exit 0
```

### 5.2 SSE 订阅与回放

```
subscribe(Last-Event-ID?):
  lock hub
  if Last-Event-ID present:
     for e in ring where e.seq > id: pending.append(e)      // 回放
     if ring.oldest.seq > id+1: 先发 {"type":"gap","from":id,"to":oldest}  // 客户端用 get_messages 补齐
  subscribers.append(this); unlock
  loop:
     wait cv (timeout 15 s) → ping 或 flush pending
     on close: mark dead, remove
publish(line):
  seq += 1; ring.push({seq, dup(line)})
  for s in subscribers: s.pending.append(ref); signal cv
```

### 5.3 会话锁状态机

```
             acquire ok
  [free] ───────────────► [owner] ── takeover by other ──► [lost]
    ▲                        │  │                              │
    │                        │  │ release / exit              │ 只读 + 横幅
    │   stale (pid dead)     │  ▼                              │
    └────────────────────────┤ [free]                         │
                             │  takeover(gen+1) ◄─────────────┘ (用户点"接管")
```

- `acquire`：`O_CREAT|O_EXCL` 写锁文件；已存在则读 pid → `processAlive(pid)` → 死则删文件重试一次 → 仍失败返回 `locked`。
- `lost` 检测：owner 在每次 `prompt` 前重读锁文件，`generation` 不符 → 自身转 `lost`。
- TUI 同样调用 `acquire`（在 `switch_session` 与首次提交前），只是 UI 表现不同（状态栏提示）。

### 5.4 审批模式

```
approval.enabled = false (default)
on pre_tool_call (events.zig bus, 同步):
  if !enabled or tool in {read, grep, ls, find}: allow
  else:
     pending[callId] = {name, args, cv}
     hub.publish(approval_required)
     wait cv (no timeout)          // agent 线程阻塞，TUI 不受影响（approval 仅 GUI 开启）
     return allow ? null : "user denied"
```

> `pre_tool_call` 已支持阻塞（hooks 引擎的 block 机制），审批是它的第二个用户，无需改 agent 循环。

### 5.5 自动降级（TUI `tui_mode = auto`）

```
report = TerminalProbe.probe()
auto → regular  if report.terminal == conhost 且 !report.vt
     → regular  if env ZPI_ALT_SCREEN=0
     → fullscreen otherwise
ZPI_ALT_SCREEN=1 强制 fullscreen；ZPI_ALT_SCREEN=0 强制 regular（优先级高于配置）
```

### 5.6 Edge Cases

| 场景 | 处理 |
|---|---|
| 浏览器未打开（无 `open`/`xdg-open`） | 打印 URL，10 s 后退出码 0 不阻塞 |
| 端口被占 | 立即退出码 1，提示 `--port 0` |
| SSE 客户端断线重连 | 浏览器 EventSource 自动重连带 `Last-Event-ID`；回放 + gap → `get_messages` |
| 两个浏览器页签 | 都是订阅者；命令都走同一 Rpc 队列，顺序执行 |
| TUI 正持有会话，GUI 切换到它 | `switch_session` 返回 `locked`；GUI 只读 + 横幅；"接管" → takeover |
| 接管后原 TUI 提交 | TUI 读到 generation 不符 → 提示"会话已被 GUI 接管"并转只读 |
| `?token=` 访问静态资源 | 任何路径都接受 `?token=`，首次即种 Cookie 并 303 到无 token URL |
| 远程模式 + 非 HTTPS | 终端醒目警告；页面顶部黄色横幅"未加密连接" |
| 请求体过大 | 413 |
| 浏览器早于服务就绪 | `/api/health` 503 → EventSource 重试 |

---

## 6. Error Handling

### 6.1 Error Taxonomy

| Code | HTTP / 事件 | Condition | User Message (UI) |
|---|---|---|---|
| unauthorized | 401 | token 缺失/错误 | 页面显示"链接无效或已过期，请重新运行 zpi gui" |
| forbidden | 403 | Host/Origin 不符 | 同上 |
| locked | SSE response `success:false` | 会话被其它前端持有 | 只读横幅"此会话正在终端中使用 · 接管" |
| lost | `lock_state` 事件 | 被接管 | 横幅"会话已被其它窗口接管" |
| gap | SSE 事件 | 回放窗口不足 | 前端静默 `get_messages` 重建 |
| provider error | `turn_error` 事件 | 模型 4xx/5xx/网络 | 内联红色块 + "重试" |
| aborted | `agent_settled{aborted:true}` | 用户停止 | 标记"已中断" |

### 6.2 Retry Strategy

- 浏览器 → 服务：EventSource 内建重连（指数退避由浏览器处理，上限 30 s）；POST 不自动重试（命令非幂等）。
- 服务 → 模型：沿用 agent 现有重试策略，不变。

### 6.3 Failure Modes

| 依赖失败 | 行为 |
|---|---|
| agent 线程 panic/退出 | hub 发 `{"type":"fatal","error":"agent crashed"}`，页面显示"服务异常，请重启 zpi gui"；服务进程保持以响应 health |
| SSE 写失败 | 标记订阅者 dead，移除，不影响其它 |
| 锁文件目录不可写 | 视为无锁（警告一次），退回"无锁模式" |
| 浏览器打不开 | 打印 URL，不报错 |

---

## 7. Security

### 7.1 Authentication & Authorization

- token：`std.crypto.random.bytes(16)` → 32 hex；仅进程内存；仅出现在启动时终端输出与首次 URL。
- Cookie：`zpi_token=<hex>; HttpOnly; SameSite=Strict; Path=/`；远程 HTTPS 加 `Secure`（由 `X-Forwarded-Proto: https` 判定）。
- `Authorization: Bearer` 同样接受（便于 curl/测试）。
- Host 校验：`Host` 必须等于 `127.0.0.1:<port>` 或 `localhost:<port>`；`--host` 模式下必须等于 `--host` 解析出的地址或 `--allow-host` 列表。
- Origin 校验（仅 `--host` 模式）：`Origin` 缺失（同源 GET/EventSource 常不发送）或等于 `https?://<Host>` 或在 `--allow-origin` 列表；否则 403。
- `/api/health` 不鉴权但只返回 `{ok, version}`。

### 7.2 Input Validation

- RPC body ≤ 1 MiB；`type` 必须在 `cmdEnum` 白名单内（已有）；所有字符串字段长度上限与 stdio 相同。
- 路径：静态路由表精确匹配，不接受 `..`；`/api/*` 之外的任何路径 404。
- 静态文件不暴露 `src/gui/web/` 之外的任何文件。

### 7.3 Data Protection

- 不写日志文件；终端只打印 URL（含 token）一次。
- 远程非 HTTPS：终端红字警告 + 页面横幅；文档 `docs/remote.md` 给 nginx 配置。
- 锁文件不含敏感信息。

---

## 8. Performance

### 8.1 Expected Load

- SSE 事件：流式输出峰值 ~200 events/s（每 token 一条 `text` 事件），每条 < 1 KB。
- 连接：页面 1 + SSE 1 + 偶发 POST，通常 ≤ 6 连接。

### 8.2 Optimization Strategy

- `SseHub.publish` 在锁内只做 `dup + append + signal`，序列化已在 agent 侧完成；SSE 线程写 socket 在锁外。
- 前端：每条消息/工具块一个 DOM 节点；`text` 事件只改最后一个节点的 `textContent`（markdown 在 `message_end` 时渲染一次）。
- ring 512 条约 ≤ 512 KB 上限。

### 8.3 启动时间预算

| 阶段 | 预算 |
|---|---|
| 配置加载 + 探测 | 200 ms |
| listen + 首个 health 响应 | 100 ms |
| 浏览器打开 → 页面可交互 | 1.2 s |
| 合计 | ≤ 2 s |

---

## 9. Testing Strategy

### 9.1 Unit Tests (Zig)

| 文件 | 覆盖 |
|---|---|
| `test_sse.zig` | 订阅/广播/退订、Last-Event-ID 回放、gap 检测、ping |
| `test_lock.zig` | acquire / locked / stale-pid / takeover / generation 校验 |
| `test_gui_server.zig` | Host 校验、token 校验（Cookie/Bearer/缺省）、404/405/413、MIME、`?token=` 303 |
| `test_probe.zig` | 6+ 环境组合 → terminal/color/degradations |
| `test_rpc.zig` | **现有，必须零改动通过**（Sink stdio 字节级一致） |

### 9.2 Integration Tests

- `test_gui_e2e.zig`：内存启动 GuiServer + mock provider（复用 `/tmp/mock_4xx.py` 思路，Zig 内置 mock HTTP），走 `prompt → SSE 收到 agent_start/text/turn_end/response`。

### 9.3 Edge Case Tests

- SSE 断连重连 + Last-Event-ID 落在 ring 之外 → gap 事件。
- 两个订阅者，一个写失败 → 另一个继续收到。
- 锁持有者 pid 不存在 → 自动获取。
- 接管后旧持有者的 `prompt` → `lost`。

### 9.4 Acceptance Criteria Mapping

| US | 测试 | 类型 |
|---|---|---|
| US-001 | test_probe + `zpi doctor` 手工（macOS Terminal） | unit + manual |
| US-002 | test_ui 新增 3 例（regular 模式不发送 1049、追加渲染、输入行重绘） | unit |
| US-003 | 现有 Windows 构建 + 真机手工 | build + manual |
| US-004 | test_gui_server 全部 | unit |
| US-005 | Playwright `first-screen.spec`（1280/390 截图、无 console error） | e2e |
| US-006 | Playwright `chat.spec`（流式/中断/错误/IME） | e2e |
| US-007 | Playwright `tools.spec`（2 工具块顺序与状态） | e2e |
| US-008 | Playwright `model-command.spec`（切换、`/` 面板、零模型引导） | e2e |
| US-009 | Playwright `sessions.spec`（2 会话切换、刷新恢复） | e2e |
| US-010 | test_lock + Playwright `lock.spec` | unit + e2e |
| US-011 | 手工：局域网设备访问；`Origin` 校验 unit | unit + manual |
| US-012 | Playwright `approval.spec` + test_sse | e2e |
| US-013–015 | 阶段 2 各一个 Playwright spec | e2e |

---

## 10. Implementation Plan

### 10.1 Phases

| 阶段 | 内容 | 依赖 |
|---|---|---|
| **P0** | `TerminalProbe` + `zpi doctor` + `tui_mode=auto` | — |
| **P1a** | `JsonSink`（agent/rpc 重构）→ test_rpc 零改动通过 | — |
| **P1b** | `SessionLock` + TUI/RPC 接入 | — |
| **P1c** | `GuiServer` + `SseHub` + auth + embed + `/api/health` + 打开浏览器 | P1a |
| **P1d** | 前端骨架：连接、首屏、会话列表、流式对话、工具块、模型/命令 | P1c |
| **P1e** | 审批模式、远程模式（Origin、警告、docs/remote.md） | P1c, P1d |
| **P2a** | 变更审查右栏（diff + 撤销） | P1d |
| **P2b** | `@文件`、图片附件 | P1d |
| **P2c** | 底部终端面板 | P1d |

P1a/P1b/P0 可并行；P1c 与 P1d 可并行（先定 4.2 的信封契约）。

### 10.2 Issue Mapping

| Issue | SPEC Sections | Priority | Depends On |
|---|---|---|---|
| #1 TerminalProbe + doctor + auto 降级 | 5.5, 4.2 Report | high | — |
| #2 JsonSink 重构（rpc 字节级不变） | 2.2, 3.4 | high | — |
| #3 SessionLock + 接入 | 3.1, 5.3 | high | — |
| #4 GuiServer + SseHub + auth | 2.2, 4.x, 5.1, 5.2, 7.x | high | #2 |
| #5 前端骨架 + 流式对话 + 工具块 | 2.2, 8.2 | high | #4 |
| #6 模型/思考/命令 + 会话列表 | — | high | #5 |
| #7 审批模式 | 5.4 | medium | #4 |
| #8 远程模式 + docs/remote.md | 7.1, 5.6 | medium | #4 |
| #9 变更审查右栏 | — | medium | #6 |
| #10 `@文件` + 图片 | — | medium | #6 |
| #11 底部终端面板 | — | low | #6 |

### 10.3 Incremental Delivery

- P0 独立可发（patch 版本 0.1.1）：老终端用户立即受益。
- P1 以 `zpi gui` 子命令形式存在，不影响 TUI/RPC；可随 0.2.0 发布。
- 审批模式默认关闭、远程模式默认不开启 → 无需 feature flag。

---

## 11. Open Questions & Risks

### 11.1 Unresolved Questions

- 远程模式首次 token 输入体验：URL 太长，平板用户如何输入？候选：终端打印二维码（纯 Zig 实现 QR 编码约 300 行）/ 6 位短码配对。**MVP 先 URL，观察反馈。**
- 会话锁在旧版 TUI（未升级）并存时的双写窗口——接受。
- 阶段 2 diff 并排视图是否需要——先做统一视图。

### 11.2 Technical Risks

| Risk | Impact | Mitigation |
|---|---|---|
| `std.http.Server` chunked writer 在长连接上的 flush 语义不符合预期 | SSE 延迟 | P1c 第一天做 spike：确认 `BodyWriter.flush` 立即发出 chunk |
| thread-per-connection 在 Windows 上的线程数 | 无（本机 < 20） | 监控；必要时改 worker pool |
| 前端无框架做 diff 视图 | 工作量 | 阶段 2；可退化为 `<pre>` + 行级高亮 |
| IME composition 在 Playwright 中难以真实模拟 | US-006 验收偏差 | 用 CDP `Input.imeSetComposition` + 手工验证 |
| 老 conhost 的 regular 模式仍有渲染边角 | US-002 验收 | 真机验证清单；`zpi doctor` 让用户可自报 |

### 11.3 Assumptions

- `pre_tool_call` 阻塞机制可在 agent 线程上安全阻塞（hooks 已如此使用）。
- `events.zig` bus 的监听器在工具工作线程执行，审批等待时该线程阻塞不影响其它工具（工具串行）。
- 浏览器 EventSource 在 HTTP/1.1 chunked 上工作正常（所有现代浏览器）。
- `ShellExecuteW` 在老 conhost 启动的进程中可用（它是 user32/shell32 的普通 API）。
