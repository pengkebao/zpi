# SessionLock：锁文件 + pid 检查 + 接管 generation，接入 TUI/RPC

## Description
新增 `src/core/session_lock.zig`。锁文件与会话 jsonl 同目录：`<session-id>.lock`，内容为单行 JSON（SPEC §3.1）：

```json
{"pid":12345,"frontend":"gui","host":"dev-mac","acquired_at":"2026-12-04T08:00:00Z","takeover_generation":1}
```

状态机见 SPEC §5.3：`free → owner → (takeover) → lost`；pid 已死则锁失效。

接入点：
- `Rpc.cmdPrompt` / `cmdSwitchSession` / `cmdNewSession` 前 `acquire`；失败 → `fail(id, cmd, "locked")` 并附 `data:{holder}`
- TUI：`submitText` 与 `/resume` 前同样 `acquire`；失败时状态栏提示"会话被 GUI 占用（pid N）· /takeover 接管"
- owner 每次 `prompt` 前重读锁文件，`generation` 不符 → 自身转 `lost`

## Acceptance Criteria
- [ ] `SessionLock.acquire(path, .{frontend, pid}) → AcquireResult{ .acquired | .locked(holder: Holder) | .no_lock_dir }`
- [ ] `O_CREAT|O_EXCL` 创建；已存在时读 pid → `processAlive(pid)`（POSIX `kill(pid,0)`，Windows `OpenProcess`）→ 死则删除并重试一次
- [ ] `release()` 删除锁文件；进程退出（含 Ctrl+C）时释放
- [ ] `takeover()`：重写锁文件，`generation+1`，返回新 generation
- [ ] `checkGeneration()`：与自身记录不符 → 返回 `.lost`
- [ ] 锁目录不可写 → 返回 `.no_lock_dir`，调用方视为无锁并警告一次
- [ ] 单元测试四态：加锁 / 已锁（存活 pid） / 死进程锁自动获取 / 接管后旧持有者 `lost`
- [ ] TUI/RPC 接入后，现有 test_rpc / test_ui 不回归
- [ ] `zig build` 与 Windows 交叉编译通过

## Dependencies
None

## Type
backend

## Priority
high

## SPEC Reference
§3.1 锁文件 · §5.3 会话锁状态机 · §4.3 locked/lost 错误码

