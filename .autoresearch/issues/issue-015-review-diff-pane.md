# 变更审查右栏：改动文件列表 + 统一 diff + 单文件/全部撤销

## Description
右栏（360px）显示本会话 `write`/`edit` 工具触碰的文件。

**数据**：新增 RPC `get_changes` → 返回 `[{path, status: M|A|D, diff}]`（基于会话开始时记录的 git HEAD 与工作区对比；未提交改动用 `git diff` + `git status --porcelain`）。实时更新：每个 `tool_execution_end`（write/edit）后刷新。

**diff 视图**（统一视图，先不做并排）：行级 +/− 高亮，文件名 + 状态徽标；> 500 行虚拟滚动或折叠。

**撤销**：单文件 `POST /api/rpc {type:"revert_file", path}` → `git checkout -- <path>`（新增文件则删除）；"全部撤销"→ 确认对话框 → 逐个 revert。撤销后列表实时更新，对话区插入系统消息"已撤销 N 个文件"。

**非 git 目录**：右栏显示"非 git 仓库，无法审查变更"，列表仍显示触碰文件但无 diff/撤销。

## Acceptance Criteria
- [ ] 本会话 write/edit 触碰的文件按顺序列出，状态徽标 M/A/D，实时更新
- [ ] 点击文件 → 统一 diff 视图，+/- 行高亮；长文件可滚动
- [ ] 单文件撤销 → 文件恢复 → 列表移除；"全部撤销"有确认对话框 → 系统消息
- [ ] 空态文案；非 git 目录的降级提示
- [ ] Playwright `review.spec`：mock 两次 edit → 2 个文件 → 看 diff → 撤销一个 → 剩 1 个
- [ ] `zig build` 通过

## Dependencies
Issue #13

## Type
fullstack

## Priority
medium

## SPEC Reference
§11.1 并排视图待定 · PRD US-013

