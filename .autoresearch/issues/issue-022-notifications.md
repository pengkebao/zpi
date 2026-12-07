# #22: 回合/审批通知

## Description
agent 完成回合或等待审批时弹系统通知，手机锁屏/切 App 也能及时知道。依赖 #21 的 PWA 图标。

设计（SPEC 5.3）：
- 权限请求时机：用户第一次点发送时 `Notification.requestPermission()`（仅一次）
- `agent_end` 且 `document.hidden` → 弹通知 "zpi 回合完成" + 助手最后一条消息前 80 字符 + icon
- 审批挂起（工具等待确认）且 `document.hidden` → 弹通知 "zpi 等待审批：<工具名>" + icon
- 流式过程中不弹（只在回合结束/等待审批时弹），同一回合最多一条完成通知（state 记 lastNotifiedTurnId 去重）
- 降级：`!('Notification' in window)` 或权限非 granted → 页面内黄条（仅审批等待时，复用 lock-banner 样式）
- 不支持 Notification API 的环境不报错、功能静默关闭
- 点击通知 → `window.focus()` + 滚动到未读区

## Acceptance Criteria
- [ ] e2e：mock provider 触发 agent_end（`document.hidden=true` 模拟）→ 断言 Notification 调用参数含 "回合完成"
- [ ] e2e：审批挂起 → 断言 Notification 调用含 "等待审批" + 工具名
- [ ] 页面可见时不弹通知
- [ ] 同一回合只弹一条（去重）
- [ ] 权限被拒 → 不弹系统通知，审批等待时显示页面内黄条
- [ ] 不支持 Notification API → 不报错、静默关闭
- [ ] 现有 e2e spec 全绿
- [ ] `zig build` 通过

## Dependencies
#21（PWA 图标 /icons/192.png）

## Type
frontend

## Priority
medium

## SPEC Reference
tasks/spec-0.2.0.md §5.3, §9.2
