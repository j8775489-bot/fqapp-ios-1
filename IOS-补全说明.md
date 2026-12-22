# iOS 功能补全说明（短剧除外）

本改动基于仓库自带的 iOS 首版（见 `IOS.md`），保留「短剧/漫剧视频在 iOS 不可用」的现状，
把其余原先只在 Android / Windows 上可用的功能补齐到 iOS。

## 补了什么、怎么补的

| 功能 | 改动后 iOS 状态 | 实现方式 |
|---|---|---|
| 听书 / 真人讲书（加密与非加密音频） | ✅ 可用 | `lib/services/ios_platform.dart` 在 iOS 上用 media_kit 播放，事件契约与 Windows 的 `_DesktopPlayer` 一致；加密音频走 Rust 的 `fq_desktop_media_open` 回环解密会话（`desktop_media.rs` 从仅 Windows 扩到 iOS） |
| 系统朗读（TTS） | ✅ 可用 | `ios/Runner/AppDelegate.swift` 新增 `FqIosBridge`，用 `AVSpeechSynthesizer` 实现 `fqapp/system_tts` 与事件通道（start / range / done / 打断与恢复） |
| 后台播放 + 锁屏「正在播放」+ 线控 | ✅ 可用 | `Info.plist` 加 `UIBackgroundModes = audio`；启动时配置 `AVAudioSession(.playback)`；`MPNowPlayingInfoCenter` / `MPRemoteCommandCenter` 实现播放暂停、上一集下一集、停止，并回传 Dart 的远程回调 |
| 系统分享 | ✅ 可用 | Swift `UIActivityViewController`（`fqapp/share`） |
| 备份与恢复（导出 / 选择 JSON 恢复） | ✅ 可用 | Dart 写临时文件 → Swift `UIDocumentPicker(forExporting:)` 存到「文件」App；恢复用 `UIDocumentPicker(forOpeningContentTypes:)` |
| 本地 TXT / EPUB 导入 | ✅ 可用 | 同上文件选择；TXT 解码：UTF-16 BOM / UTF-8 → Swift 端 GB18030 兜底（对齐 Windows 的 CP54936） |
| 整本 TXT 导出 | ✅ 可用 | `fqapp/downloads saveText` → 存到「文件」App |
| 阅读亮度跟随设置 / 常亮 | ✅ 可用 | Swift 实现 `fqapp/reader`（`UIScreen.main.brightness`、`isIdleTimerDisabled`）与 `fqapp/reader/events`（电量、充电、系统亮度） |
| 阅读字体导入 | ✅ 可用 | Swift `UIDocumentPicker` 选 ttf/otf/ttc → 复制到 Application Support/fonts |
| 拔耳机自动暂停 | ✅ 可用 | 监听 `AVAudioSession.routeChangeNotification(oldDeviceUnavailable)` → 回调 `onAudioBecomingNoisy` |
| 短剧 / 漫剧视频 | ❌ 仍不可用（按需求不做） | `platform_capabilities.dart` 的 `supportsVideoPlayback` 在 iOS 保持 false |
| 番茄小说账号登录 + 导入番茄书架 / 阅读历史 | ✅ 可用 | Swift `FanqieLoginController`（WKWebView 全屏模态窗口）实现 `fqapp/fanqie_account`（login / cancelLogin / clearSession）；域名白名单、会话 Cookie 读取与 Android `FanqieAccountPlugin` 一致；采集快照的落盘 / 分卷 / 导出在 `ios_platform.dart` 的 `fqapp/library_backup` 里按 Windows 版同一格式实现 |
| 音量键翻页、墨水屏刷新、悬浮窗 | ❌ 不适用 | iOS 无对应系统能力，沿用原降级 |

## 改了哪些文件

- `lib/services/ios_platform.dart`（新增）：iOS 进程内平台适配器
  - `fqapp/native_player`：media_kit 纯音频播放器（position / duration / playing / buffering / completed / error / created 事件，play/pause/seek/setRate/setVolume，startPositionMs 起播定位）
  - `fqapp/native_player` 的 `startListenForeground` / `stopListenForeground` / `setKeepScreenOn`：转发到 Swift 桥
  - `fqapp/library_backup`（saveBackup / openBackup / storeFanqieCapture / latestFanqieCapture / storeFanqieCapturePart / readFanqieCapturePart / exportFanqieCapture）、`fqapp/local_books`（pickBookFile）、`fqapp/downloads`（saveText）
  - `fqapp/reader`、`fqapp/share`、`fqapp/system_tts`、`fqapp/player_system_ui`、`fqapp/fanqie_account`：转发原生通道
  - `eink-refresh` / `volume-key` / `fair_memory` 返回空实现
- `lib/main.dart`：`_prepareRuntime()` 里在 iOS 上调用 `IosPlatform.instance.initialize()`
- `lib/services/desktop_media.dart`：新增 `_openCoreLibrary()`，iOS 用 `DynamicLibrary.process()` 查找静态链接的 Rust 导出符号（其余平台不变）
- `pubspec.yaml` / `pubspec.lock`：新增 `media_kit_libs_ios_audio: 1.1.4`（只带 iOS 音频解码库，不影响 APK 体积；lock 已按 pub.dev 的 sha256 手工补条目，保持 `--enforce-lockfile` 可用）
- `rust/Cargo.toml`：`reqwest` 的 `blocking` 特性对 `cfg(any(windows, target_os = "ios"))` 生效
- `rust/src/lib.rs`：`desktop_fetch` / `desktop_media` 模块从仅 `windows` 扩到 `windows` + `ios`
- `rust/build.rs`：C 流式解密核心（`native/crypto_core` + tiny-AES，AES-128 ECB 配置）在 `ios` 目标上也用 `cc` 编译
- `ios/Runner/AppDelegate.swift`：新增 `FqIosBridge`（TTS、reader、share、番茄官方登录、文件选择/导出、GB18030 解码、锁屏信息与远程控制、音频会话与中断/拔耳机通知）与 `FanqieLoginController`（WKWebView 登录窗口）
- `ios/Runner/Info.plist`：新增 `UIBackgroundModes = [audio]`、`NSAppTransportSecurity.NSAllowsLocalNetworking = true`

未改动：`.github/workflows/*`、`ios/Runner.xcodeproj`、`scripts/build_rust_ios.sh`、Android / Windows 代码。

## 构建（与 IOS.md 相同）

在 macOS 上（或直接推送到 GitHub 触发 `ios-ipa.yml`）：

```bash
flutter config --no-enable-swift-package-manager
flutter pub get
rustup target add aarch64-apple-ios
cp ios/Flutter/Signing.xcconfig.example ios/Flutter/Signing.xcconfig   # 填入 DEVELOPMENT_TEAM
bash ./scripts/build_rust_ios.sh        # 需联网无影响；会多编 C 解密核心进 libfqapi_core.a
cd ios && pod install --repo-update && cd ..   # 新增 media_kit_libs_ios_audio pod
flutter build ios --release --no-codesign
```

产物 `build/ios/iphoneos/Runner.app`，按 `IOS.md` 打包未签名 IPA 后用 Sideloadly / AltStore 自签安装。

## 真机自测清单（建议按顺序）

1. 首次启动 → 首页推荐 / 搜索 / 加入书架 → 能正常打开（验证 Rust 静态库、后端初始化）。
2. 阅读页：打开一本书 → 调亮度、常亮、翻页 → 退出阅读后屏幕亮度应恢复；字号/字体导入可选。
3. 阅读页「听书」→ 选系统朗读：应有声音、逐句高亮推进、语速设置生效；锁屏后（设置里打开「后台播放」）应继续朗读并显示锁屏播放控件。
4. 阅读页「听书」→ 选真人讲书（加密音频）：应正常播放、拖动进度、切下一章；锁屏控件可播放/暂停/上一集/下一集。
5. 设置 → 数据 → 备份与恢复：导出 JSON 到「文件」App；换设备/删除后选择该文件能恢复。
6. 书架/阅读页的「导入本地书籍」：选 TXT（含 GBK 编码）与 EPUB，能进书架并打开。
7. 缓存页整本导出 TXT → 保存到「文件」App 成功。
8. 设置 → 数据 → 导入番茄书架 →「从番茄账号读取」：弹出「番茄官方登录」窗口，在官方页面用手机号登录并完成滑块/短信验证 → 点「完成登录，读取书架」→ 采集进度推进，出现「书架数据已保存，解析后即可预览并导入」→ 解析并入书架；右上角菜单「退出网页登录」后再次点读取，应不再自动登录。
9. 分享（如书评/短剧分享不可用场景）：复制链接降级路径正常。

## 注意事项 / 已知风险

- 本次改动在 Windows 上编写，**未能在本机编译验证**（没有 Flutter/Xcode）；若 `flutter analyze` 或 Xcode 报错，把报错贴回来即可快速修。
- `media_kit_libs_ios_audio` 体积约十几 MB，会增大 IPA；它只声明 iOS 平台，Android/Windows 构建不受影响。
- 听书加密音频依赖 `desktop_media.rs` 在 iOS 上编译通过：该模块用 `reqwest::blocking` + 标准库 TCP + C 解密核心；若 `cargo rustc --target aarch64-apple-ios` 报错，优先检查 `cc` 是否找到 iphoneos SDK（`xcrun --sdk iphoneos --show-sdk-path`）。
- iOS 系统朗读的音色列表来自 `AVSpeechSynthesisVoice.speechVoices()`，每个音色的标识用 JSON 存在既有偏好字段 `system_tts_engine` 里，与 Android/Windows 的字符串格式互不影响。
- 系统朗读的 AVSpeechUtterance 语速映射为 `0.5 × 应用语速`（AVSpeechUtterance 以 0.5 为正常语速，上限 1.0），因此应用内 2 倍速及以上实际封顶在系统最大语速。
- 真机若遇到后台听书被系统挂起，确认 Info.plist 的 `UIBackgroundModes` 生效，且设置里「后台播放」已打开。
- 许可：原项目 GPL-3.0，改动同样遵循。