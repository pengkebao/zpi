# #23: fan-in + 全量回归 + 0.2.0 发布

## Description
合并 #17-#22 六个分支，跑全量回归，打 0.2.0 发布。

范围：
- 依次合并 #17 #18 #19 #20 #21 #22 到 main（冲突手动解）
- 全量回归：
  - `zig build`（debug）+ `zig build -Dtarget=x86_64-windows-gnu`（Windows x64 交叉）通过
  - `zig build test` 全绿（1024+ tests，含新增 test_sse_concurrent / test_ss_migrate / test_theme_json）
  - `test_gui_server.zig` 连续 20 次 0 失败（SseHub 回归）
  - 11 个 e2e spec 全绿（9 现有 + theme.spec + pwa.spec；projects.spec 已含迁移场景）
  - SseHub 并发测试 20 连跑 0 失败
- 发布：
  - `version.txt` → 0.2.0
  - `tools/release.sh` 构建 8 平台（macos×2, linux×4, windows×2）
  - GitHub Release v0.2.0（10 assets：8 二进制 + SHA256SUMS + version.txt）
  - tag v0.2.0 推两个 remote（GitHub + GitLab）
  - 官网 `site/main.js` 终端 demo banner 更新到 0.2.0、下载表更新
  - 服务器部署：`latest` symlink → 0.2.0，SHA 校验
- 验收：install.sh 链路 + 手机 PWA 安装 + 锁屏通知 + 换主题刷新换色（用户实测）

## Acceptance Criteria
- [ ] 6 分支全部合入 main，无冲突残留
- [ ] zig build（debug + windows x64）通过
- [ ] zig build test 全绿
- [ ] SseHub 并发测试 20 连跑 0 失败
- [ ] 11 e2e spec 全绿
- [ ] GitHub Release v0.2.0 上线（10 assets）
- [ ] tag v0.2.0 在 GitHub + GitLab 两个 remote
- [ ] 官网 banner/下载表更新到 0.2.0
- [ ] 服务器 latest → 0.2.0，SHA 匹配
- [ ] install.sh 链路验证通过
- [ ] 用户实测：手机 PWA 安装 + 锁屏通知 + 换主题换色

## Dependencies
#17, #18, #19, #20, #21, #22

## Type
infra

## Priority
high

## SPEC Reference
tasks/spec-0.2.0.md §10.1 Wave 3, §10.3
