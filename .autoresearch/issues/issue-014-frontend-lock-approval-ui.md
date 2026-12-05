# 会话锁 UI（只读横幅 + 接管）+ 审批 UI（允许/拒绝）

> ✅ **DONE** `69dd451` — 后端锁接入 rpc（configureLock/acquireInitialLock/prompt 复检/takeover_session/get_state.lock）；前端横幅+接管+只读；审批 UI 已就位并由 e2e 覆盖。e2e lock.spec（11）+ approval.spec（8）全绿；native + Windows x64 干净。关键修复：丢失/切换锁时 dropLock 不删文件（否则对手进程可重新获取、永远看不到接管）。

## Description
**会话锁 UI**（依赖后端 issue #5）：
- `switch_session`/`prompt` 返回 `success:false, error:"locked", data:{holder:{frontend,pid}}` → 对话区顶部横幅"此会话正在<终端/其它窗口>中使用（pid N）"，输入框禁用
- 横幅上"接管"按钮 → `takeover_session` RPC → 成功后横幅消失、输入恢复
- 收到 `lock_state{state:"lost"}` → 横幅"会话已被其它窗口接管"，输入禁用

**审批 UI**（依赖后端 issue #9）：
- 工具条审批开关（默认关）；`get_state.approvalEnabled` 同步
- 收到 `approval_required` → 对应工具块变为待审批态，显示参数摘要 + "允许 / 拒绝"按钮；对话区显示"等待审批"提示
- 点击 → `POST /api/approve`；工具块继续执行或显示"已拒绝"

## Acceptance Criteria
- [x] locked 响应 → 横幅 + 输入禁用；"接管"后恢复
- [x] `lock_state lost` → 横幅 + 输入禁用
- [x] 审批开关同步 `get_state.approvalEnabled`；开启后 mock 触发 bash → 出现允许/拒绝；允许 → tool_end；拒绝 → 工具结果显示 user denied
- [x] 等待审批时提示可见；关闭开关 → 待审批项自动放行
- [x] Playwright `lock.spec`、`approval.spec` 通过
- [x] `zig build` 通过

## Dependencies
Issue #13, #5, #9

## Type
frontend

## Priority
medium

## SPEC Reference
§5.3 锁状态机 · §5.4 审批 · §6.1 locked/lost 文案

