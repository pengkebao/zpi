# Issues — zpi GUI（含老终端降级）

来源：`tasks/prd-gui.md` + `tasks/spec-gui.md`。

## 依赖图与并行波次

```
波次 1（无依赖，并行）     #1 TerminalProbe/doctor ─┐   #4 JsonSink ──┐   #5 SessionLock
                           #2 tui_mode=auto ◄─ #1    │                 │
                           #3 Win 降级 ◄─ #1         │                 │
波次 2                      #6 SseHub ◄──────────────┼─────────────────┘
                            #7 GuiServer ◄─ #6        │
波次 3（并行）              #8 auth ◄─ #7             │   #9 approval ◄─ #7
                            #10 remote ◄─ #8          │
波次 4                      #11 前端骨架 ◄─ #7,#8 ────┘
波次 5                      #12 流式对话 ◄─ #11
波次 6（并行）              #13 工具块/模型/命令 ◄─ #12
                            #14 锁/审批 UI ◄─ #13,#5,#9
波次 7（并行）              #15 diff 右栏 ◄─ #13      #16 @/图片/终端 ◄─ #13
```

状态（✅ 已交付 · 🚧 进行中 · ⬜ 待办）：#1–#16 ✅ 全部交付（#15 diff 右栏 14 项 e2e；#16 @提及/图片/终端 17 项 e2e）。

阶段 0（#1–#3）可独立发 0.1.1。阶段 1（#4–#14）为 0.2.0。

## 实现方式
`/goal .autoresearch/issues/issue-NNN-*.md` 逐个实现；并行波次可用 `/graph`。
