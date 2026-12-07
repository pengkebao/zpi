# #18: encodeCwd 无损编码 + 存量迁移

## Description
现在 `encodeCwd` 把 `/` `\` `:` 都编码成 `-`（有损）：`/a/b` 和 `/a-b` 会撞目录，前端还得靠"解码回退"补丁显示 cwd。改成无损 percent-encoding + 启动时自动迁移存量目录。

规则（SPEC 3.1 / 5.2）：
- 新编码：剥前导 `/` 后，`%` → `%25`（先转义），`/` → `%2F`，`\` → `%5C`，`:` → `%3A`，其余保留
- 单射性：任意两个不同绝对路径编码后不同（单元测试证明）
- 妙处：纯字母数字路径（如 `/Users/p/zpi`）新旧编码恰好相同，大部分目录无需迁移
- 迁移识别：目录名去 `--` 包围后**不含 `%`** 且**含 `-`**
- 迁移算法：读目录内所有会话文件 header 的真实 cwd；唯一 → 重命名为新编码；多个不一致 → 跳过 + stderr warn；目标已存在 → 跳过（幂等）
- 整个迁移包在 catch 里：任何失败不影响启动
- 前端 `#cwd` 的"解码回退"分支删除（真实 cwd 总能从项目列表解析）
- e2e `projects.spec.mjs` 的 seed encodeCwd 同步为新规则

## Acceptance Criteria
- [ ] `encodeCwd` 单元测试：不同 cwd → 不同编码（含 `/a/b` vs `/a-b`、含 `:` 路径、含 `%` 路径）
- [ ] `test_ss_migrate.zig`：临时目录造 3 种旧目录（可迁移 / 多 cwd 冲突 / 目标已存在）+ 1 个新编码目录 → 断言迁移结果
- [ ] 迁移幂等：二次扫描不重复迁移
- [ ] 迁移失败不影响启动（保留旧目录 + warn）
- [ ] 前端"解码回退"分支已删除
- [ ] e2e `projects.spec.mjs` 全绿（seed 已同步），加旧编码目录迁移场景断言
- [ ] `zig build` + `zig build -Dtarget=x86_64-windows` 通过

## Dependencies
无

## Type
backend

## Priority
high

## SPEC Reference
tasks/spec-0.2.0.md §2.2B, §3.1, §5.2, §9.1
