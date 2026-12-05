# JsonSink 抽象：Session.json_out → 函数指针 sink，test_rpc 零改动通过

## Description
**现状**：`src/core/agent.zig:690` 的 `jsonEvent()` 直接向 `self.json_out: ?std.Io.File` 调用 `writeStreamingAll`——事件出口硬编码为文件。GUI 需要"一个事件 → N 个 SSE 订阅者"的扇出。

本 issue 把出口抽象为 sink，**agent/rpc 的行为必须字节级不变**：

```zig
pub const JsonSink = struct {
    ctx: ?*anyopaque,
    write: *const fn (ctx: ?*anyopaque, line: []const u8) void,   // line 不含换行
};
// Session: json_out: ?File  →  json_sink: ?JsonSink
```

提供 `JsonSink.toFile(io, file)` 便捷构造（内部追加 `\n` 并 `writeStreamingAll`，与原先一致）。`--mode json`、`--mode rpc` 路径在 `main.zig` 同步改用它。

## Acceptance Criteria
- [ ] `Session` 字段改名 `json_sink: ?JsonSink`；`jsonEvent()` 调用 `sink.write(sink.ctx, line)`，换行由 file sink 负责追加（保持 stdout 输出与原先逐字节一致）
- [ ] `JsonSink.toFile()` 与一个可注入的测试 sink（收集到 ArrayList）
- [ ] **`test_rpc.zig` 零改动全部通过**；`--mode json` 的一次对话输出与重构前 `diff` 为空（用 mock provider 录制对比）
- [ ] 单元测试：测试 sink 收到的事件顺序/内容与 json_out 路径一致
- [ ] 1046 现有测试通过；`zig build` 与 Windows 交叉编译通过

## Dependencies
None

## Type
backend

## Priority
high

## SPEC Reference
§2.2 JsonSink · §3.4 Migration · §1.3 发现 3

