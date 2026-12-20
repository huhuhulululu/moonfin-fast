# Vele

原生 macOS Jellyfin / Emby 客户端：SwiftUI + URLSession (HTTP/2) + AVPlayer，以 SwiftPM 多模块包组织。

## 模块结构

- `Sources/VeleCore`（仅依赖 Foundation，支持 Linux 与 macOS）：数据模型、客户端请求、磁盘缓存、图片 URL 选择、首页并行加载、旧版配置迁移。
- `Sources/VelePlayer`（macOS）：播放请求模型与本地 ffmpeg 无重编码 HLS 转封装服务（`LocalRemux`、`LocalFileServer`）。
- `Sources/Vele`（macOS 可执行程序）：应用入口、状态管理、图片降采样缓存与 SwiftUI 视图。

## 构建与打包（macOS 15+）

```bash
swift build
swift build -c release
scripts/bundle.sh org.vele.app Vele.app
open Vele.app
```

首次启动时，若 `vele.session` 或 `vele.deviceId` 为空，会自动从旧版 defaults domain `org.moonfin.fast` 一次性迁移 `moonfinfast.session` 与 `moonfinfast.deviceId`。磁盘缓存目录位于 `Caches/org.vele.app`。

## 播放路径

1. mp4/m4v/mov 且 `SupportsDirectPlay` → 直连流 `/Videos/{id}/stream?Static=true` 直接喂 AVPlayer。
2. 服务端返回 `TranscodingUrl` → 走服务端 HLS。
3. 服务端关闭转码/封装（`EnableVideoPlaybackTranscoding` / `EnablePlaybackRemuxing` = false，`TranscodingUrl` 为空）且容器是 mkv 等 AVPlayer 不支持的格式：
   - 需要 `/opt/homebrew/bin/ffmpeg`（`brew install ffmpeg`）。
   - ffmpeg `-c copy -tag:v hvc1`（无重编码）把直连流本地封成 event HLS（6 s 分片），`NWListener` 在 `127.0.0.1` 起临时 HTTP 服务（支持 Range）喂给 AVPlayer。
   - 若直连流发生 302 跳转，先由 URLSession 跟到最终地址再交给 ffmpeg，避免 Range 请求异常。
   - 关闭时 terminate ffmpeg、删临时目录；续播位置按 `-ss` 起点 + 当前时间上报 `/Sessions/Playing/Stopped`。

## 安全说明

播放器用于本地转封装的临时 HTTP 服务（`LocalFileServer`）显式仅绑定 IPv4 回环地址 `127.0.0.1`（不监听通配地址或局域网网卡），仅面向本机进程提供分片读取；若无法建立回环监听则启动直接失败，不回退到通配监听，停止或失败时会立即释放监听端口。

## 测试

`Tests/mock_jellyfin.py` 是本地 Jellyfin/Emby mock 服务器，`Tests/VeleCoreTests` 与 `Tests/VelePlayerTests` 是 XCTest 测试集。

```bash
python3 Tests/run_core_tests.py
swift test --filter VelePlayerTests
```

`Tests/run_core_tests.py` 会在空闲本地端口启动 mock 服务器、等待就绪后执行 `swift test`，并在退出前按 PID 清理 mock 进程。

CI 见 `.github/workflows/ci.yml`：`macos-15` 上执行 release 构建、`scripts/bundle.sh` 打包与 `swift test --filter VelePlayerTests`，`ubuntu-latest` 上运行 `python3 Tests/run_core_tests.py`。
