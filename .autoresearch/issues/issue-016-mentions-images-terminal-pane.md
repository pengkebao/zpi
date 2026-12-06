# @文件提及 + 图片附件 + 底部终端面板

## Description
三项增强（PRD US-014、US-015）：

**`@文件`**：输入 `@` → 弹出文件搜索（`git ls-files` + 未跟踪，fuzzy 子序列匹配，前 20 个）→ 选择后插入 `@path`。新增 RPC `search_files {query}`。

**图片附件**：拖拽/粘贴到输入框 → 缩略图 + 文件名 → 随消息发送（复用 TUI 图片附件链路：`prompt` 命令的 `images` 字段）。超过 provider 限制 → 提示并阻止。

**底部终端面板**：默认折叠为"终端"标签；展开 240px 显示 bash 工具 stdout/stderr 流（ANSI → 样式，复用 `markdown.js` 的转义）；"清空"按钮；对话区高度自适应无双滚动条。

## Acceptance Criteria
- [x] `@` 搜索弹出、键盘选择、插入 `@path`（`search_files` RPC：git ls-files + 未跟踪，fuzzy 子序列匹配，top 20）
- [x] 粘贴/拖拽图片 → 缩略图 + 文件名（最多 4 张，可单张移除）；发送 → `prompt` 请求含 `images: [{data, mime}]`
- [x] 终端面板折叠/展开（聊天头 ▁ + 面板内 ▾）；bash 工具流式输出镜像（增量 append，命令头高亮）；清空按钮；非 bash 工具不污染
- [x] Playwright `mentions.spec`（7 项）、`terminal-pane.spec`（10 项）通过
- [x] `zig build` 通过（native + Windows x64）

## 实施备注
- `fuzzyScore` 前缀匹配得分为负（-10 加分），无匹配哨兵用 `-1_000_000`（不能用 -1，会与好匹配混淆）
- 终端镜像基于 `tool_execution_update.partialResult`（全量前缀），按 callId diff 增量 append；快速 bash（无流式 tick）在 `endTool` 补写
- Esc 行为区分：命令面板（`/`）清空输入，@提及面板保留 `@…` 文本

## Dependencies
Issue #13

## Type
frontend

## Priority
low

## SPEC Reference
PRD US-014、US-015

