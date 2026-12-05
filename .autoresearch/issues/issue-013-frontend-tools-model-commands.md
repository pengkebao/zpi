# 工具调用块 + 模型/思考选择器 + / 命令面板 + 零模型引导

## Description
四项让 GUI 功能对齐 TUI 的核心交互：

**工具块**：`tool_execution_start` → 一行 `▸ <name> <args 摘要>` + 旋转指示；`tool_execution_update` → 实时输出片段；`tool_execution_end` → 耗时 + 成功/失败色。点击展开完整参数/输出（> 20 行内部滚动）。展开状态按会话记忆。

**模型/思考**：输入框上方工具条：模型选择器（`get_available_models` 按供应商分组）；思考等级（`get_available_thinking_levels`，只列当前模型支持的）；切换即 `set_model` / `set_thinking_level`，`get_state` 确认。

**`/` 命令面板**：输入 `/` → `get_commands` 列表 → 上下键选择、Enter 执行、Esc 关闭；命令结果以系统消息显示。

**零模型引导**：`get_state.model == ""` 时首屏显示引导卡（"还没有配置模型" + 等价 `/login` 入口 + 文档链接），不崩溃。

## Acceptance Criteria
- [ ] 工具块按时间顺序；运行中 accent 边框 + 旋转；结束显示耗时与状态色；点击展开/收起；切换会话再回来展开状态保持
- [ ] 模型选择器按供应商分组；切换后 `get_state.model` 更新；下一条消息用新模型（mock 记录请求体）
- [ ] 思考等级只显示当前模型支持的档位
- [ ] `/` 面板键盘可用；`/new`、`/help` 等命令结果以系统消息显示
- [ ] 零模型环境：引导卡可见，输入框禁用，无报错
- [ ] Playwright `tools.spec`（2 个工具块顺序/状态）、`model-command.spec`（切换、面板、引导）通过
- [ ] `zig build` 通过

## Dependencies
Issue #12

## Type
frontend

## Priority
high

## SPEC Reference
§4.1 RPC 命令 · §8.2

