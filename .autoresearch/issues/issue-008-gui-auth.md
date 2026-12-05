# 鉴权与安全：token、Cookie、Host/Origin 校验、?token= 303

## Description
新增 `src/gui/auth.zig`，接入 issue #7 的校验钩子（SPEC §7）。

**token**：`std.crypto.random.bytes(16)` → 32 hex，进程启动时生成，仅存内存。

**校验顺序**（每个请求）：
1. `Host` 头必须等于 `127.0.0.1:<port>` / `localhost:<port>`（`--host` 模式：等于 `--host` 地址或在 `--allow-origin` 列表）→ 否则 403
2. `--host` 模式下 `Origin` 若存在必须同源或在 `--allow-origin` → 否则 403
3. token：Cookie `zpi_token` 或 `Authorization: Bearer` → 否则 401
4. 例外：`/api/health` 跳过 3；任何路径带 `?token=` 且正确 → `Set-Cookie: zpi_token=…; HttpOnly; SameSite=Strict; Path=/`（远程 HTTPS 加 `Secure`，由 `X-Forwarded-Proto: https` 判定）+ `303 Location: <同路径无 query>`

## Acceptance Criteria
- [ ] 无 token → 401 `{"error":"unauthorized"}`；错误 token → 401
- [ ] Cookie 正确 → 200；`Authorization: Bearer` 正确 → 200
- [ ] `GET /?token=<correct>` → 303 + Set-Cookie（含 HttpOnly、SameSite=Strict）；随后 `GET /` 带 Cookie → 200
- [ ] `Host: evil.com` → 403；`--host` 模式 `Origin: https://evil.com` → 403；同源 Origin → 200
- [ ] 远程 + `X-Forwarded-Proto: https` → Cookie 含 `Secure`
- [ ] 请求体 > 1 MiB → 413
- [ ] 响应头 `X-Content-Type-Options: nosniff`、无 `Server` 版本泄露
- [ ] 单元测试覆盖以上全部；`zig build` 与 Windows 交叉编译通过

## Dependencies
Issue #7

## Type
backend

## Priority
high

## SPEC Reference
§7.1 Auth · §7.2 Input Validation · §4.3 Error Responses · §1.3 token 传递

