# @文件提及 + 图片附件 + 底部终端面板

## Description
三项增强（PRD US-014、US-015）：

**`@文件`**：输入 `@` → 弹出文件搜索（`git ls-files` + 未跟踪，fuzzy 子序列匹配，前 20 个）→ 选择后插入 `@path`。新增 RPC `search_files {query}`。

**图片附件**：拖拽/粘贴到输入框 → 缩略图 + 文件名 → 随消息发送（复用 TUI 图片附件链路：`prompt` 命令的 `images` 字段）。超过 provider 限制 → 提示并阻止。

**底部终端面板**：默认折叠为"终端"标签；展开 240px 显示 bash 工具 stdout/stderr 流（ANSI → 样式，复用 `markdown.js` 的转义）；"清空"按钮；对话区高度自适应无双滚动条。

## Acceptance Criteria
- [ ] `@` 搜索弹出、键盘选择、插入 `@path`；发送后 mock 收到含 `@path` 的消息
- [ ] 拖拽图片 → 缩略图 + 文件名；发送 → 请求含 image；超限提示
- [ ] 终端面板折叠/展开；bash 输出 50 行可滚动；ANSI 颜色渲染；清空按钮
- [ ] Playwright `mentions.spec`、`terminal-pane.spec` 通过
- [ ] `zig build` 通过

## Dependencies
Issue #13

## Type
frontend

## Priority
low

## SPEC Reference
PRD US-014、US-015

