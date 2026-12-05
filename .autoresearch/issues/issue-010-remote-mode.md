# 远程模式：--host、--allow-origin、非 HTTPS 警告、docs/remote.md

## Description
让 `zpi gui --host 0.0.0.0` 可从局域网/公网访问（用户选择 4B 纳入 MVP）。

**安全前提**：token 与对话内容在 HTTP 下明文传输。非 HTTPS 时：
- 终端打印红字醒目警告（5 行框）
- 页面顶部黄色横幅"未加密连接 · 仅在可信网络使用"（通过 `/api/health` 返回 `tls: false` 判断）

**HTTPS 识别**：直连 TLS（本 issue 不做）或反向代理 `X-Forwarded-Proto: https`。

**文档** `docs/remote.md`：nginx 片段（`proxy_pass`、`proxy_http_version 1.1`、`proxy_set_header Connection ""`、`proxy_buffering off`、`X-Forwarded-Proto`、SSE 的 `proxy_read_timeout 3600`）+ systemd/launchd 让 zpi gui 常驻的示例。

## Acceptance Criteria
- [ ] `--host <addr>` 生效；未指定时永远 `127.0.0.1`（无 `0.0.0.0` 默认）
- [ ] `--host` + 请求 `Origin` 不在白名单 → 403（复用 issue #8）
- [ ] 非 HTTPS + `--host`：终端打印警告；页面显示横幅
- [ ] `X-Forwarded-Proto: https` → 无警告、无横幅、Cookie 带 Secure
- [ ] `docs/remote.md` 完成，含可复制的 nginx 配置
- [ ] 手工：另一台设备通过 `http://<lan-ip>:<port>/?token=` 打开并完成一轮对话
- [ ] 单元测试：TLS 判定、Origin 白名单解析；`zig build` 与 Windows 交叉编译通过

## Dependencies
Issue #8

## Type
infra

## Priority
medium

## SPEC Reference
§7.1 Origin · §5.6 远程非 HTTPS · §4.3

