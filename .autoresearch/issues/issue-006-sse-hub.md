# SSE spike + SseHub：订阅/广播/Last-Event-ID 回放/ping

## Description
**先做 spike（半天）**：验证 `std.http.Server.respondStreaming` 返回的 `BodyWriter` 调用 `flush()` 时 chunk 是否立即到达客户端（SPEC §11.2 首要风险）。用一个最小服务 + `curl -N` 观察。若 flush 不立即发出，记录发现并在本 issue 内改用 `transfer_encoding = .none` + `connection: close` 或其它可行方案，更新 SPEC。

然后实现 `src/gui/sse.zig`——纯内存事件总线，不知道 HTTP：

```zig
pub const SseHub = struct {
    pub fn init(alloc) SseHub
    pub fn sink(self) JsonSink                    // 接 issue #4 的 sink，publish 用
    pub fn subscribe(self, conn_id) *Subscriber   // 带 Last-Event-ID 回放
    pub fn unsubscribe(self, *Subscriber)
    pub fn close(self)                            // 唤醒所有等待者退出
}
Subscriber: { pending: ArrayList(Entry), cv, dead: bool, next(timeout) ?Entry }
```

事件信封（SPEC §4.2）：`id: <seq>\nevent: message\ndata: {"seq":N,"event":<line>}\n\n`

## Acceptance Criteria
- [ ] spike 结论写入 `docs/sse-spike.md`（flush 行为、结论、采用方案）
- [ ] `publish(line)`：`seq` 原子递增；ring 保留最近 512 条（owned）；唤醒所有订阅者
- [ ] `subscribe(last_event_id)`：回放 ring 中 `seq > id` 的条目；若 `id` 早于 ring 最早条目，先发 `{"type":"gap","from":id,"to":<oldest>}`
- [ ] 15 秒无事件 → `next()` 返回超时信号，调用方发 `: ping\n\n`
- [ ] `close()`：所有 `next()` 立即返回 `.closed`
- [ ] 单元测试 ≥ 8：单订阅者顺序、多订阅者广播、退订后不收、回放、gap、close 唤醒、并发 publish 无丢无重
- [ ] `zig build` 与 Windows 交叉编译通过

## Dependencies
Issue #4

## Type
backend

## Priority
high

## SPEC Reference
§3.2 SseHub · §5.2 订阅与回放 · §4.2 事件信封

