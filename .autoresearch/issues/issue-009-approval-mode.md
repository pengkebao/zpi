# 审批模式：pre_tool_call 拦截 + approval_required 事件 + /api/approve

## Description
**现状**：`src/core/events.zig` 的 `pre_tool_call` 监听器可同步阻塞工具调用并返回拒绝原因（hooks 引擎已这样用）。审批模式是它的第二个用户，**不改 agent 循环**。

新增 `src/gui/approval.zig`：`ApprovalGate{ enabled: atomic(bool), pending: HashMap(callId, Pending) }`，注册为 `pre_tool_call` 监听器。

**逻辑**（SPEC §5.4）：
```
if !enabled or tool in {read, grep, ls, find, glob}: allow
pending[callId] = {name, args_json, cv}
hub.publish({"type":"approval_required","callId":…,"name":…,"argsJson":…})
wait cv           // agent 线程阻塞
return allow ? null : "user denied"
```

`POST /api/approve {"callId","allow"}` 唤醒。`set_approval {enabled}` RPC 命令切换开关；关闭时所有 pending 自动放行。

## Acceptance Criteria
- [ ] 新 RPC 命令 `set_approval`（stdio 与 HTTP 都可用），`get_state` 返回 `approvalEnabled`
- [ ] 开启后 bash/write/edit 工具触发 `approval_required` 事件；read/grep/ls/find 不触发
- [ ] `/api/approve allow=true` → 工具执行，后续 `tool_execution_end` 正常；`allow=false` → 工具结果为 `user denied`（is_error）
- [ ] 等待期间无超时；关闭审批模式 → 所有 pending 立即放行
- [ ] 未知 callId 的 approve → 404
- [ ] 单元测试：enabled/disabled、白名单工具、allow/deny、关闭放行
- [ ] 集成测试：mock provider 触发 bash → SSE 收到 approval_required → approve → tool_end
- [ ] `zig build` 与 Windows 交叉编译通过

## Dependencies
Issue #7

## Type
backend

## Priority
medium

## SPEC Reference
§5.4 审批模式 · §4.2 approval_required · §1.3 发现 4

