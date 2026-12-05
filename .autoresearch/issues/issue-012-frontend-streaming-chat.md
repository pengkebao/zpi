# 流式对话：乐观渲染、token 追加、中断、错误内联、IME、Markdown

## Description
在 issue #11 的骨架上实现对话主路径。

**发送**：Enter 发送 / Shift+Enter 换行；**IME 组合期间（`compositionstart`…`compositionend`）Enter 不发送**。发送后用户消息立即渲染（乐观），`POST /api/rpc {type:"prompt"}`。

**流式**：SSE `text` 事件（`contentIndex` 标识当前段）按 token 追加到最后一个助手节点的 `textContent`；`message_end` 时对该节点做一次 Markdown 渲染（流式期间是纯文本，避免每 token 重排）。

**中断**：流式期间发送按钮变"停止"；点击 → `POST /api/rpc {type:"abort"}`；收到 `agent_settled{aborted:true}` → 标记"已中断"。

**错误**：`turn_error` → 内联红色错误块 + "重试"按钮（重发上一条 prompt）。

**Markdown**（`markdown.js`，极简）：代码块（语言标签 + 复制按钮）、行内 code、无序/有序列表、标题、粗体/斜体。不做嵌套复杂语法；HTML 一律转义。

## Acceptance Criteria
- [ ] Enter 发送、Shift+Enter 换行；`compositionstart` 后按 Enter 不触发发送（Playwright CDP `Input.imeSetComposition` 验证）
- [ ] 发送后用户消息 ≤ 50 ms 内出现；助手文本逐 token 追加，无整段替换（MutationObserver 计数验证）
- [ ] 流式期间输入框可继续输入；停止按钮点击 ≤ 100 ms 内发出 abort；收到 aborted 后显示"已中断"
- [ ] Markdown：代码块带语言与复制按钮；行内 code；列表；标题；HTML 转义（输入 `<script>` 不执行）
- [ ] 模拟 provider 500 → 红色错误块 + "重试"；点重试 → 重新发送
- [ ] Playwright `chat.spec`：mock SSE 发 3 个 chunk → 完成；中途 abort；500 错误 —— 三条路径通过
- [ ] 无 console error；`zig build` 通过

## Dependencies
Issue #11

## Type
frontend

## Priority
high

## SPEC Reference
§4.2 事件 · §6.1 错误文案 · §8.2 前端优化

