# moonfin-fast

Moonfin 3.2.0 的 macOS 原生重写：Flutter/Dart → SwiftUI + URLSession(HTTP/2) + AVPlayer，单文件 `MoonfinFast.swift`。

## 构建（macOS 15+，Apple Silicon）

```bash
swiftc -O -swift-version 5 -parse-as-library MoonfinFast.swift -o MoonfinFast \
  -framework SwiftUI -framework AppKit -framework AVKit -framework AVFoundation
./MoonfinFast
```

## 播放路径

1. mp4/m4v/mov 且 `SupportsDirectPlay` → 直连流 `/Videos/{id}/stream?Static=true` 直接喂 AVPlayer。
2. 服务端给了 `TranscodingUrl` → 走 Emby HLS。
3. 服务端关了转码/封装（`EnableVideoPlaybackTranscoding` / `EnablePlaybackRemuxing` = false，`TranscodingUrl` 为空）且容器是 mkv 等 AVPlayer 不认的格式：
   - 需要 `/opt/homebrew/bin/ffmpeg`（`brew install ffmpeg`）。
   - ffmpeg `-c copy -tag:v hvc1`（无重编码）把直连流本地封成 event HLS（6 s 分片），`NWListener` 在 127.0.0.1 起临时 HTTP 服务（支持 Range）喂给 AVPlayer。
   - Emby 直连流会 302 到 CDN 域名，先用 URLSession 跟到最终地址再交给 ffmpeg（ffmpeg 自己跟 302 后 Range 会错乱，读到 ~100KB 就 EOF）。
   - 关闭时 terminate ffmpeg、删临时目录；续播位置按 `-ss` 起点 + 当前时间上报 `/Sessions/Playing/Stopped`。

## 测试

`tests/mock_jellyfin.py` 是本地 Jellyfin mock 服务器；`tests/main.swift` 对 `MFClient` 跑端到端断言（登录、Views、Resume、NextUp、Latest、搜索、Seasons、Episodes、PlaybackInfo、流地址、图片 URL、播放进度上报、磁盘缓存）。

```bash
swiftc -swift-version 5 -O MoonfinFast.swift tests/main.swift -o coretest
python3 tests/mock_jellyfin.py 18096 &
./coretest   # 期望 ALL OK
```

CI 见 `.github/workflows/ci.yml`：macos-15 上编译 SwiftUI 全量，ubuntu-latest 上跑核心端到端测试。
