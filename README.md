# moonfin-fast

Moonfin 3.2.0 的 macOS 原生重写：Flutter/Dart → SwiftUI + URLSession(HTTP/2) + AVPlayer，单文件 `MoonfinFast.swift`。

## 构建（macOS 15+，Apple Silicon）

```bash
swiftc -O -swift-version 5 -parse-as-library MoonfinFast.swift -o MoonfinFast \
  -framework SwiftUI -framework AppKit -framework AVKit -framework AVFoundation
./MoonfinFast
```

## 测试

`tests/mock_jellyfin.py` 是本地 Jellyfin mock 服务器；`tests/main.swift` 对 `MFClient` 跑端到端断言（登录、Views、Resume、NextUp、Latest、搜索、Seasons、Episodes、PlaybackInfo、流地址、图片 URL、播放进度上报、磁盘缓存）。

```bash
swiftc -swift-version 5 -O MoonfinFast.swift tests/main.swift -o coretest
python3 tests/mock_jellyfin.py 18096 &
./coretest   # 期望 ALL OK
```

CI 见 `.github/workflows/ci.yml`：macos-15 上编译 SwiftUI 全量，ubuntu-latest 上跑核心端到端测试。
