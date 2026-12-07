# #17: SseHub 竞态修复

## Description
SseHub 是 GUI 流式渲染的地基（ring buffer + gap marker + semaphore 唤醒）。已知 `test_gui_server` 的并发测试 ~1/5 偶发失败——`sse.zig` 里有真实 race。远程/多标签页场景下必须稳。

修复原则（SPEC 2.2A / 5.1）：
- **测试先行**：先写 `test_sse_concurrent.zig`（2 订阅者 + 1 发布方 × 2000 事件）复现 flake，再修，修完 20 连跑 0 失败
- **公共 API 不动**：`subscribe/next/publish/removeIo`、ring buffer + gap marker + permit 唤醒语义全部保留，前端/e2e 零改动
- 嫌疑点 1：`subscribe` 的 cursor 计算（锁#1）与 `subs.append`（锁#2）之间有窗口，publish 可插入 → 合并为单次持锁
- 嫌疑点 2：`next` 的"解锁检查 → waitTimeout"之间 publish 的 post 可能被后续 `drainPermits` 误吞 → wait 返回后循环顶部已复检 ring（现有行为），确认 drain 时机
- 退路：若 race 在 `std.Io.Semaphore` 实现层，subscriber 改用"锁内 seq 快照 + 条件轮询"替代 semaphore（API 不变）

## Acceptance Criteria
- [ ] `test_sse_concurrent.zig`：2 订阅者 + 1 发布方 × 2000 事件，每订阅者 seq 从 0 严格递增、无重复、全部收齐
- [ ] 交错场景：每 10 条 publish 插一次 subscribe/unsubscribe，仍无丢失/重复
- [ ] `zig test test_gui_server.zig` 连续 20 次运行 0 失败
- [ ] SseHub 公共 API 签名不变（`subscribe/next/publish/removeIo/deinit`）
- [ ] 现有 9 个 e2e spec 全绿
- [ ] `zig build` + `zig build -Dtarget=x86_64-windows` 通过

## Dependencies
无

## Type
backend

## Priority
high

## SPEC Reference
tasks/spec-0.2.0.md §2.2A, §5.1, §9.1
