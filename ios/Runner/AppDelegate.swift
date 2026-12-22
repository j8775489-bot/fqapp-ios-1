import AVFoundation
import Flutter
import MediaPlayer
import UIKit
import UniformTypeIdentifiers
import WebKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    FqIosBridge.configureAudioSession()
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    FqIosBridge.shared.attach(registry: engineBridge.pluginRegistry)
  }
}

/// iOS 端原生通道桥。
///
/// Dart 侧 `lib/services/ios_platform.dart` 负责听书音频（media_kit）以及
/// 备份 / 本地书 / TXT 导出的读写逻辑，本桥补齐 Dart 做不到的部分：
/// - `fqapp/system_tts` + `fqapp/system_tts_events`：AVSpeechSynthesizer 系统朗读；
/// - `fqapp/reader` + `fqapp/reader/events`：阅读亮度、常亮、字体选择；
/// - `fqapp/share`：系统分享面板（UIActivityViewController）；
/// - `fqapp/fanqie_account`：番茄官方登录（WKWebView 模态窗口，读取官方会话
///   Cookie 交给 Dart 侧采集书架 / 阅读历史，对齐 Android `FanqieAccountPlugin`）；
/// - `fqapp/ios_bridge`：文件选择 / 文件导出（UIDocumentPicker）、GB18030 解码、
///   空闲计时器、锁屏「正在播放」信息与远程控制按键。
final class FqIosBridge: NSObject, AVSpeechSynthesizerDelegate {
  static let shared = FqIosBridge()

  private var bridgeChannel: FlutterMethodChannel?

  // MARK: 番茄官方登录

  private var fanqieLogin: FanqieLoginController?
  private var fanqiePending: FlutterResult?

  // MARK: 系统朗读（AVSpeechSynthesizer）

  private let synthesizer = AVSpeechSynthesizer()
  private var utteranceIds: [ObjectIdentifier: String] = [:]
  private var ttsEventSink: FlutterEventSink?
  private var ttsVoice: AVSpeechSynthesisVoice?
  /// AVSpeechUtterance.rate：0.5 为正常语速，范围 0…1。
  private var ttsRate: Float = 0.5

  // MARK: 阅读亮度 / 事件

  private var readerEventSink: FlutterEventSink?
  private var readerTimer: Timer?
  private var readerSession: String = ""
  private var originalBrightness: CGFloat?

  // MARK: 锁屏「正在播放」

  private var remoteInstalled = false
  private var artworkURL: String = ""
  private var artworkTask: URLSessionDataTask?
  private var artwork: MPMediaItemArtwork?

  // MARK: 文件选择器

  private var activePicker: DocumentPickerCoordinator?

  /// EventChannel 的 handler 需要被强引用，否则会被释放。
  private var streamRefs: [EventSinkHolder] = []

  private override init() {
    super.init()
    synthesizer.delegate = self
    let center = NotificationCenter.default
    center.addObserver(
      self,
      selector: #selector(onAudioInterruption(_:)),
      name: AVAudioSession.interruptionNotification,
      object: nil
    )
    center.addObserver(
      self,
      selector: #selector(onRouteChange(_:)),
      name: AVAudioSession.routeChangeNotification,
      object: nil
    )
  }

  /// 播放类音频会话：静音键下也出声，并配合 Info.plist 的 UIBackgroundModes=audio
  /// 支持锁屏 / 后台播放（听书与系统朗读共用）。
  static func configureAudioSession() {
    let session = AVAudioSession.sharedInstance()
    do {
      try session.setCategory(
        .playback,
        mode: .default,
        options: [.allowAirPlay, .allowBluetoothA2DP]
      )
      try session.setActive(true)
    } catch {
      NSLog("fqapp: configure AVAudioSession failed: \(error.localizedDescription)")
    }
    UIDevice.current.isBatteryMonitoringEnabled = true
  }

  // MARK: 通道注册

  func attach(registry: FlutterPluginRegistry) {
    guard let registrar = registry.registrar(forPlugin: "FqIosBridge") else { return }
    let messenger = registrar.messenger()

    let bridge = FlutterMethodChannel(name: "fqapp/ios_bridge", binaryMessenger: messenger)
    bridge.setMethodCallHandler { [weak self] call, result in
      self?.handleBridge(call, result)
    }
    bridgeChannel = bridge

    let tts = FlutterMethodChannel(name: "fqapp/system_tts", binaryMessenger: messenger)
    tts.setMethodCallHandler { [weak self] call, result in
      self?.handleTts(call, result)
    }

    let ttsEvents = EventSinkHolder(
      onListen: { [weak self] sink in
        self?.ttsEventSink = sink
        return nil
      },
      onCancel: { [weak self] in
        self?.ttsEventSink = nil
        return nil
      }
    )
    streamRefs.append(ttsEvents)
    FlutterEventChannel(name: "fqapp/system_tts_events", binaryMessenger: messenger)
      .setStreamHandler(ttsEvents)

    let reader = FlutterMethodChannel(name: "fqapp/reader", binaryMessenger: messenger)
    reader.setMethodCallHandler { [weak self] call, result in
      self?.handleReader(call, result)
    }

    let readerEvents = EventSinkHolder(
      onListen: { [weak self] sink in
        guard let self, let sink else { return nil }
        self.startReaderEvents(sink)
        return nil
      },
      onCancel: { [weak self] in
        self?.stopReaderEvents()
        return nil
      }
    )
    streamRefs.append(readerEvents)
    FlutterEventChannel(name: "fqapp/reader/events", binaryMessenger: messenger)
      .setStreamHandler(readerEvents)

    let share = FlutterMethodChannel(name: "fqapp/share", binaryMessenger: messenger)
    share.setMethodCallHandler { [weak self] call, result in
      self?.handleShare(call, result)
    }

    let fanqie = FlutterMethodChannel(name: "fqapp/fanqie_account", binaryMessenger: messenger)
    fanqie.setMethodCallHandler { [weak self] call, result in
      self?.handleFanqie(call, result)
    }
  }

  // MARK: - fqapp/system_tts

  private func handleTts(_ call: FlutterMethodCall, _ result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any] ?? [:]
    switch call.method {
    case "engines":
      var engines: [[String: String]] = [
        ["package": "ios", "label": "iOS 默认中文语音"]
      ]
      for voice in Self.sortedVoices() {
        let payload: [String: Any] = [
          "identifier": voice.identifier,
          "name": voice.name,
          "locale": voice.language,
        ]
        if let data = try? JSONSerialization.data(withJSONObject: payload, options: []),
           let encoded = String(data: data, encoding: .utf8) {
          engines.append(["package": encoded, "label": "\(voice.name) (\(voice.language))"])
        }
      }
      result(["defaultEngine": "ios", "engines": engines])

    case "initialize":
      stopSpeech()
      ttsVoice = resolveVoice(args["engine"] as? String)
      let rate = (args["rate"] as? NSNumber)?.doubleValue ?? 1.0
      // 应用侧 1.0 为正常语速；AVSpeechUtterance 以 0.5 为正常，0…1 为合法范围。
      ttsRate = Float(min(max(0.5 * rate, 0.1), 1.0))
      activateAudio()
      // 单句最大长度：与 Windows 适配器一致，按句子切分由 Dart 侧负责。
      result(300)

    case "speak":
      guard let text = args["text"] as? String, let id = args["id"] as? String else {
        result(FlutterError(code: "bad_args", message: "朗读参数无效", details: nil))
        return
      }
      let queue = (args["queue"] as? Bool) ?? false
      // queue=false 表示“替换队列”，先打断当前句；queue=true 表示追加到队尾。
      if !queue {
        stopSpeech()
      }
      let utterance = AVSpeechUtterance(string: text)
      utterance.voice = ttsVoice ?? Self.defaultVoice()
      utterance.rate = ttsRate
      utterance.volume = 1.0
      utteranceIds[ObjectIdentifier(utterance)] = id
      activateAudio()
      synthesizer.speak(utterance)
      result(nil)

    case "stop", "pause", "shutdown":
      stopSpeech()
      result(nil)

    case "settings":
      // iOS 的朗读音色由系统「设置 → 辅助功能 → 朗读内容」管理，无需跳转。
      result(nil)

    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func stopSpeech() {
    utteranceIds.removeAll()
    if synthesizer.isSpeaking || synthesizer.isPaused {
      _ = synthesizer.stopSpeaking(at: .immediate)
    }
  }

  private func activateAudio() {
    try? AVAudioSession.sharedInstance().setActive(true)
  }

  private static func defaultVoice() -> AVSpeechSynthesisVoice? {
    AVSpeechSynthesisVoice(language: "zh-CN")
      ?? AVSpeechSynthesisVoice(language: "zh-Hans-CN")
      ?? AVSpeechSynthesisVoice(language: "zh-TW")
      ?? AVSpeechSynthesisVoice(language: "en-US")
  }

  private static func sortedVoices() -> [AVSpeechSynthesisVoice] {
    AVSpeechSynthesisVoice.speechVoices().sorted { a, b in
      let az = a.language.hasPrefix("zh") ? 0 : 1
      let bz = b.language.hasPrefix("zh") ? 0 : 1
      if az != bz { return az < bz }
      if a.language != b.language { return a.language < b.language }
      return a.name < b.name
    }
  }

  private func resolveVoice(_ engine: String?) -> AVSpeechSynthesisVoice? {
    guard let engine, engine.hasPrefix("{"),
          let data = engine.data(using: .utf8),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
      return Self.defaultVoice()
    }
    if let identifier = obj["identifier"] as? String,
       let voice = AVSpeechSynthesisVoice(identifier: identifier) {
      return voice
    }
    if let name = obj["name"] as? String {
      let locale = obj["locale"] as? String
      for voice in AVSpeechSynthesisVoice.speechVoices() where voice.name == name {
        if locale == nil || voice.language == locale {
          return voice
        }
      }
    }
    return Self.defaultVoice()
  }

  private func emitTts(_ event: [String: Any]) {
    let deliver: () -> Void = { [weak self] in
      guard let sink = self?.ttsEventSink else { return }
      sink(event)
    }
    if Thread.isMainThread {
      deliver()
    } else {
      DispatchQueue.main.async(execute: deliver)
    }
  }

  // AVSpeechSynthesizerDelegate

  func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didStart utterance: AVSpeechUtterance) {
    guard let id = utteranceIds[ObjectIdentifier(utterance)] else { return }
    emitTts(["type": "start", "id": id])
  }

  func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
    guard let id = utteranceIds.removeValue(forKey: ObjectIdentifier(utterance)) else { return }
    emitTts(["type": "done", "id": id])
  }

  func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
    utteranceIds.removeValue(forKey: ObjectIdentifier(utterance))
  }

  func speechSynthesizer(
    _ synthesizer: AVSpeechSynthesizer,
    willSpeakRangeOfSpeechString characterRange: NSRange,
    utterance: AVSpeechUtterance
  ) {
    guard let id = utteranceIds[ObjectIdentifier(utterance)] else { return }
    // NSRange.location 与 Dart 字符串的 UTF-16 码元下标一致。
    emitTts(["type": "range", "id": id, "start": characterRange.location])
  }

  // MARK: - 音频会话通知（来电打断 / 拔耳机）

  @objc private func onAudioInterruption(_ note: Notification) {
    guard let info = note.userInfo,
          let raw = info[AVAudioSessionInterruptionTypeKey] as? UInt,
          let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
    let optionRaw = info[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
    let options = AVAudioSession.InterruptionOptions(rawValue: optionRaw)
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      if type == .began {
        // 临时打断：保留续播意图，等系统交还音频后发 focus_resume。
        self.emitTts(["type": "interrupted", "keepFocus": true])
      } else if type == .ended, options.contains(.shouldResume) {
        self.emitTts(["type": "focus_resume"])
      }
    }
  }

  @objc private func onRouteChange(_ note: Notification) {
    guard let info = note.userInfo,
          let raw = info[AVAudioSessionRouteChangeReasonKey] as? UInt,
          let reason = AVAudioSession.RouteChangeReason(rawValue: raw),
          reason == .oldDeviceUnavailable else { return }
    DispatchQueue.main.async { [weak self] in
      self?.bridgeChannel?.invokeMethod("becomingNoisy", arguments: nil)
    }
  }

  // MARK: - fqapp/reader

  private func handleReader(_ call: FlutterMethodCall, _ result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any] ?? [:]
    switch call.method {
    case "start":
      readerSession = args["session"] as? String ?? ""
      applyBrightness(args["brightness"])
      result(readerStatus())
    case "setBrightness":
      applyBrightness(args["brightness"])
      result(true)
    case "keepScreenOn":
      UIApplication.shared.isIdleTimerDisabled = (args["on"] as? Bool) ?? false
      result(nil)
    case "stop", "suspend":
      restoreBrightness()
      result(nil)
    case "setImmersive":
      result(nil)
    case "pickFont":
      pickFont(result)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  /// 亮度 <= 0（-1）表示跟随系统：不改系统亮度。
  private func applyBrightness(_ raw: Any?) {
    guard let value = (raw as? NSNumber)?.doubleValue, value >= 0 else { return }
    if originalBrightness == nil {
      originalBrightness = UIScreen.main.brightness
    }
    UIScreen.main.brightness = CGFloat(min(max(value, 0.02), 1.0))
  }

  private func restoreBrightness() {
    if let original = originalBrightness {
      UIScreen.main.brightness = original
      originalBrightness = nil
    }
  }

  private func readerStatus() -> [String: Any] {
    var status: [String: Any] = [
      "session": readerSession,
      "timestamp": Int(Date().timeIntervalSince1970 * 1000),
      "systemBrightness": Double(UIScreen.main.brightness),
    ]
    let device = UIDevice.current
    if device.batteryLevel >= 0 {
      status["battery"] = Int((device.batteryLevel * 100).rounded())
    }
    status["charging"] = device.batteryState == .charging || device.batteryState == .full
    return status
  }

  private func startReaderEvents(_ sink: @escaping FlutterEventSink) {
    readerEventSink = sink
    readerTimer?.invalidate()
    sink(readerStatus())
    readerTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
      guard let self, let current = self.readerEventSink else { return }
      current(self.readerStatus())
    }
  }

  private func stopReaderEvents() {
    readerTimer?.invalidate()
    readerTimer = nil
    readerEventSink = nil
  }

  private func pickFont(_ result: @escaping FlutterResult) {
    var types: [UTType] = [.font]
    for ext in ["ttf", "otf", "ttc"] {
      if let type = UTType(filenameExtension: ext), !types.contains(type) {
        types.append(type)
      }
    }
    presentOpenPicker(types: types) { urls in
      guard let url = urls.first else { result(nil); return }
      let fm = FileManager.default
      guard let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
      else { result(nil); return }
      let dir = support.appendingPathComponent("fonts", isDirectory: true)
      do {
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let name = url.lastPathComponent
        let stamp = Int(Date().timeIntervalSince1970 * 1_000_000)
        let target = dir.appendingPathComponent("\(stamp)-\(name)")
        if fm.fileExists(atPath: target.path) {
          try fm.removeItem(at: target)
        }
        try fm.copyItem(at: url, to: target)
        result(["path": target.path, "name": name])
      } catch {
        result(FlutterError(code: "copy_failed", message: "字体保存失败", details: nil))
      }
    }
  }

  // MARK: - fqapp/share

  private func handleShare(_ call: FlutterMethodCall, _ result: @escaping FlutterResult) {
    guard call.method == "shareText",
          let args = call.arguments as? [String: Any],
          let text = args["text"] as? String else {
      result(FlutterMethodNotImplemented)
      return
    }
    DispatchQueue.main.async { [weak self] in
      guard let self, let top = self.topViewController() else { result(false); return }
      let controller = UIActivityViewController(activityItems: [text], applicationActivities: nil)
      if let popover = controller.popoverPresentationController {
        popover.sourceView = top.view
        popover.sourceRect = CGRect(
          x: top.view.bounds.midX,
          y: top.view.bounds.midY,
          width: 0,
          height: 0
        )
        popover.permittedArrowDirections = []
      }
      top.present(controller, animated: true) { result(true) }
    }
  }

  // MARK: - fqapp/fanqie_account（番茄官方登录）

  private func handleFanqie(_ call: FlutterMethodCall, _ result: @escaping FlutterResult) {
    switch call.method {
    case "login":
      if fanqieLogin != nil || fanqiePending != nil {
        result(FlutterError(code: "LOGIN_BUSY", message: "登录窗口正在处理", details: nil))
        return
      }
      guard let top = topViewController() else {
        result(FlutterError(code: "NO_ACTIVITY", message: "应用窗口不可用", details: nil))
        return
      }
      let args = call.arguments as? [String: Any] ?? [:]
      let preferredDark = args["dark"] as? Bool
      let eink = (args["eink"] as? Bool) ?? false
      let systemDark = top.traitCollection.userInterfaceStyle == .dark
      let controller = FanqieLoginController(
        preferredDark: preferredDark ?? systemDark,
        eink: eink
      )
      controller.onFinish = { [weak self] cookie in
        guard let self else { return }
        self.fanqieLogin = nil
        let pending = self.fanqiePending
        self.fanqiePending = nil
        pending?(cookie)
      }
      fanqieLogin = controller
      fanqiePending = result
      top.present(controller, animated: true)

    case "cancelLogin":
      // finish 会触发 onFinish，把 pending 的 login 以 nil 结束。
      fanqieLogin?.finish(with: nil)
      result(nil)

    case "clearSession":
      if fanqieLogin != nil || fanqiePending != nil {
        result(FlutterError(code: "LOGIN_BUSY", message: "登录窗口正在处理", details: nil))
        return
      }
      FanqieLoginController.clearSession { result(nil) }

    default:
      result(FlutterMethodNotImplemented)
    }
  }

  // MARK: - fqapp/ios_bridge

  private func handleBridge(_ call: FlutterMethodCall, _ result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any] ?? [:]
    switch call.method {
    case "pickFile":
      let exts = (args["extensions"] as? [String]) ?? []
      var types: [UTType] = []
      for ext in exts {
        if let type = UTType(filenameExtension: ext), !types.contains(type) {
          types.append(type)
        }
      }
      if types.isEmpty { types = [.item] }
      presentOpenPicker(types: types) { urls in
        guard let url = urls.first else { result(nil); return }
        result(["name": url.lastPathComponent, "path": url.path])
      }

    case "saveFile":
      guard let path = args["path"] as? String, FileManager.default.fileExists(atPath: path)
      else { result(false); return }
      let url = URL(fileURLWithPath: path)
      DispatchQueue.main.async { [weak self] in
        guard let self, let top = self.topViewController(), self.activePicker == nil else {
          result(false)
          return
        }
        let picker = UIDocumentPickerViewController(forExporting: [url], asCopy: true)
        let coordinator = DocumentPickerCoordinator { [weak self] urls in
          self?.activePicker = nil
          result(!urls.isEmpty)
        }
        self.activePicker = coordinator
        picker.delegate = coordinator
        top.present(picker, animated: true)
      }

    case "decodeText":
      if let typed = call.arguments as? FlutterStandardTypedData {
        result(Self.decodeText(typed.data))
      } else {
        result(nil)
      }

    case "setIdleTimerDisabled":
      UIApplication.shared.isIdleTimerDisabled = (args["on"] as? Bool) ?? false
      result(nil)

    case "setNowPlaying":
      updateNowPlaying(args)
      result(nil)

    case "clearNowPlaying":
      clearNowPlaying()
      result(nil)

    default:
      result(FlutterMethodNotImplemented)
    }
  }

  /// UTF-8 → UTF-16 BOM → GB18030 → Latin-1 依次尝试。
  static func decodeText(_ data: Data) -> String? {
    if let text = String(data: data, encoding: .utf8) {
      return text.replacingOccurrences(of: "\u{FEFF}", with: "")
    }
    if data.count >= 2 {
      let bom = [UInt8](data.prefix(2))
      if bom == [0xFF, 0xFE], let text = String(data: data, encoding: .utf16LittleEndian) {
        return text.replacingOccurrences(of: "\u{FEFF}", with: "")
      }
      if bom == [0xFE, 0xFF], let text = String(data: data, encoding: .utf16BigEndian) {
        return text.replacingOccurrences(of: "\u{FEFF}", with: "")
      }
    }
    let gb = CFStringConvertEncodingToNSStringEncoding(
      CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
    )
    if let ns = NSString(data: data, encoding: gb) {
      return ns as String
    }
    return String(data: data, encoding: .isoLatin1)
  }

  private func presentOpenPicker(types: [UTType], completion: @escaping ([URL]) -> Void) {
    DispatchQueue.main.async { [weak self] in
      guard let self, self.activePicker == nil, let top = self.topViewController() else {
        completion([])
        return
      }
      let picker = UIDocumentPickerViewController(forOpeningContentTypes: types, asCopy: true)
      let coordinator = DocumentPickerCoordinator { [weak self] urls in
        self?.activePicker = nil
        completion(urls)
      }
      self.activePicker = coordinator
      picker.delegate = coordinator
      top.present(picker, animated: true)
    }
  }

  // MARK: - 锁屏「正在播放」与远程控制

  private func updateNowPlaying(_ args: [String: Any]) {
    installRemoteCommandsIfNeeded()
    let center = MPRemoteCommandCenter.shared()
    let playing = (args["playing"] as? Bool) ?? false
    let hasPrev = (args["hasPrev"] as? Bool) ?? false
    let hasNext = (args["hasNext"] as? Bool) ?? false
    center.playCommand.isEnabled = true
    center.pauseCommand.isEnabled = true
    center.togglePlayPauseCommand.isEnabled = true
    center.nextTrackCommand.isEnabled = hasNext
    center.previousTrackCommand.isEnabled = hasPrev
    center.stopCommand.isEnabled = true

    let title = (args["title"] as? String) ?? ""
    let episode = (args["episode"] as? String) ?? ""
    let positionMs = (args["positionMs"] as? NSNumber)?.doubleValue ?? 0
    let durationMs = (args["durationMs"] as? NSNumber)?.doubleValue ?? 0
    let speed = max((args["speed"] as? NSNumber)?.doubleValue ?? 1.0, 0.01)

    var info: [String: Any] = [
      MPMediaItemPropertyTitle: title,
      MPMediaItemPropertyArtist: episode,
      MPMediaItemPropertyPlaybackDuration: durationMs / 1000.0,
      MPNowPlayingInfoPropertyElapsedPlaybackTime: positionMs / 1000.0,
      MPNowPlayingInfoPropertyPlaybackRate: playing ? speed : 0.0,
      MPNowPlayingInfoPropertyDefaultPlaybackRate: speed,
    ]
    if let artwork {
      info[MPMediaItemPropertyArtwork] = artwork
    }
    MPNowPlayingInfoCenter.default().nowPlayingInfo = info

    let cover = (args["coverUrl"] as? String) ?? ""
    if cover != artworkURL {
      artworkURL = cover
      artwork = nil
      artworkTask?.cancel()
      artworkTask = nil
      if !cover.isEmpty, let url = URL(string: cover) {
        loadArtwork(url)
      }
    }
  }

  private func loadArtwork(_ url: URL) {
    let task = URLSession.shared.dataTask(with: url) { [weak self] data, _, _ in
      guard let data, let image = UIImage(data: data) else { return }
      DispatchQueue.main.async {
        guard let self, self.artworkURL == url.absoluteString else { return }
        let artwork = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
        self.artwork = artwork
        guard var info = MPNowPlayingInfoCenter.default().nowPlayingInfo else { return }
        info[MPMediaItemPropertyArtwork] = artwork
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
      }
    }
    artworkTask = task
    task.resume()
  }

  private func installRemoteCommandsIfNeeded() {
    guard !remoteInstalled else { return }
    remoteInstalled = true
    let center = MPRemoteCommandCenter.shared()
    _ = center.playCommand.addTarget { [weak self] _ in
      self?.sendRemote("playPause")
      return .success
    }
    _ = center.pauseCommand.addTarget { [weak self] _ in
      self?.sendRemote("playPause")
      return .success
    }
    _ = center.togglePlayPauseCommand.addTarget { [weak self] _ in
      self?.sendRemote("playPause")
      return .success
    }
    _ = center.nextTrackCommand.addTarget { [weak self] _ in
      self?.sendRemote("next")
      return .success
    }
    _ = center.previousTrackCommand.addTarget { [weak self] _ in
      self?.sendRemote("prev")
      return .success
    }
    _ = center.stopCommand.addTarget { [weak self] _ in
      self?.sendRemote("stop")
      return .success
    }
  }

  private func sendRemote(_ action: String) {
    DispatchQueue.main.async { [weak self] in
      self?.bridgeChannel?.invokeMethod("remoteAction", arguments: ["action": action])
    }
  }

  private func clearNowPlaying() {
    MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    let center = MPRemoteCommandCenter.shared()
    center.playCommand.isEnabled = false
    center.pauseCommand.isEnabled = false
    center.togglePlayPauseCommand.isEnabled = false
    center.nextTrackCommand.isEnabled = false
    center.previousTrackCommand.isEnabled = false
    center.stopCommand.isEnabled = false
    artworkTask?.cancel()
    artworkTask = nil
    artworkURL = ""
    artwork = nil
  }

  // MARK: - 工具

  private func topViewController() -> UIViewController? {
    let windows = UIApplication.shared.connectedScenes
      .compactMap { $0 as? UIWindowScene }
      .flatMap { $0.windows }
    let window = windows.first(where: { $0.isKeyWindow }) ?? windows.first(where: { !$0.isHidden })
    var top = window?.rootViewController
    while let presented = top?.presentedViewController {
      top = presented
    }
    return top
  }
}

/// UIDocumentPicker 的 delegate 需要强引用；完成（选中或取消）后由持有者释放。
final class DocumentPickerCoordinator: NSObject, UIDocumentPickerDelegate {
  private let completion: ([URL]) -> Void

  init(_ completion: @escaping ([URL]) -> Void) {
    self.completion = completion
    super.init()
  }

  func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
    completion(urls)
  }

  func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
    completion([])
  }
}

/// FlutterEventChannel 的 stream handler 适配器。
final class EventSinkHolder: NSObject, FlutterStreamHandler {
  private let listen: (FlutterEventSink?) -> FlutterError?
  private let cancel: () -> FlutterError?

  init(
    onListen: @escaping (FlutterEventSink?) -> FlutterError?,
    onCancel: @escaping () -> FlutterError?
  ) {
    self.listen = onListen
    self.cancel = onCancel
    super.init()
  }

  func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
    listen(events)
  }

  func onCancel(withArguments arguments: Any?) -> FlutterError? {
    cancel()
  }
}

/// 番茄官方登录窗口（对齐 Android `FanqieAccountPlugin`）：
/// - WKWebView 只允许 https 的官方域名（fanqienovel.com / snssdk.com / bytedance.com /
///   zijieapi.com 及其子域），登录、短信与人机验证都在官方页面内完成；
/// - 不注入脚本读取输入框 / Cookie / 验证答案，只做版面缩放（页面尺寸指标）；
/// - 会话保存在 WKWebsiteDataStore.default()，点「返回」不会清登录态，只有 clearSession 才退出；
/// - 点「完成登录，读取书架」时把发给 fanqienovel.com 的 Cookie 原样交给 Dart。
final class FanqieLoginController: UIViewController, WKNavigationDelegate, WKUIDelegate {
  private static let startURL = URL(string: "https://fanqienovel.com/main/writer/login")!
  private static let allowedHosts = ["fanqienovel.com", "snssdk.com", "bytedance.com", "zijieapi.com"]

  private let preferredDark: Bool
  private let eink: Bool
  var onFinish: ((String?) -> Void)?

  private var webView: WKWebView?
  private let hintLabel = UILabel()
  private let progressBar = UIProgressView(progressViewStyle: .bar)
  private var progressObservation: NSKeyValueObservation?
  private var fitTimer: Timer?
  private var finished = false

  init(preferredDark: Bool, eink: Bool) {
    self.preferredDark = preferredDark
    self.eink = eink
    super.init(nibName: nil, bundle: nil)
    modalPresentationStyle = .fullScreen
  }

  required init?(coder: NSCoder) {
    fatalError("init(coder:) has not been implemented")
  }

  private var dark: Bool { !eink && preferredDark }
  private var canvas: UIColor { eink ? .white : (dark ? Self.rgb(0x151517) : Self.rgb(0xF6F6F6)) }
  private var ink: UIColor { eink ? .black : (dark ? Self.rgb(0xF5F1EB) : Self.rgb(0x262522)) }
  private var muted: UIColor { eink ? .black : (dark ? Self.rgb(0xA7A39E) : Self.rgb(0x706C66)) }
  private var accent: UIColor { eink ? .black : Self.rgb(0xC73D29) }

  private static func rgb(_ hex: UInt32) -> UIColor {
    UIColor(
      red: CGFloat((hex >> 16) & 0xFF) / 255.0,
      green: CGFloat((hex >> 8) & 0xFF) / 255.0,
      blue: CGFloat(hex & 0xFF) / 255.0,
      alpha: 1.0
    )
  }

  override var preferredStatusBarStyle: UIStatusBarStyle {
    dark ? .lightContent : .darkContent
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = canvas
    let safe = view.safeAreaLayoutGuide

    let back = textButton("返回") { [weak self] in self?.finish(with: nil) }
    let title = UILabel()
    title.text = "番茄官方登录"
    title.font = .boldSystemFont(ofSize: 17)
    title.textColor = ink
    title.textAlignment = .center
    title.setContentHuggingPriority(.defaultLow, for: .horizontal)
    title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    let fit = textButton("适应全页") { [weak self] in self?.fitViewport(force: true) }
    let bar = UIStackView(arrangedSubviews: [back, title, fit])
    bar.axis = .horizontal
    bar.alignment = .center
    bar.translatesAutoresizingMaskIntoConstraints = false

    hintLabel.text = "登录状态会在本机保留。验证时自动缩放，也可双指放大。"
    hintLabel.font = .systemFont(ofSize: 12)
    hintLabel.textColor = muted
    hintLabel.numberOfLines = 0
    hintLabel.translatesAutoresizingMaskIntoConstraints = false

    progressBar.progressTintColor = accent
    progressBar.trackTintColor = .clear
    progressBar.translatesAutoresizingMaskIntoConstraints = false

    let done = UIButton(type: .system)
    done.setTitle("完成登录，读取书架", for: .normal)
    done.titleLabel?.font = .systemFont(ofSize: 15, weight: .medium)
    done.setTitleColor(eink ? .black : .white, for: .normal)
    done.backgroundColor = eink ? .white : accent
    done.layer.cornerRadius = 14
    done.layer.borderWidth = eink ? 1 : 0
    done.layer.borderColor = UIColor.black.cgColor
    done.addTarget(self, action: #selector(onDone), for: .touchUpInside)
    done.translatesAutoresizingMaskIntoConstraints = false

    let footerNote = UILabel()
    footerNote.text = "登录与人机验证请在官方页面内完成"
    footerNote.font = .systemFont(ofSize: 11)
    footerNote.textColor = muted
    footerNote.textAlignment = .center
    footerNote.translatesAutoresizingMaskIntoConstraints = false

    let config = WKWebViewConfiguration()
    config.websiteDataStore = .default()
    config.defaultWebpagePreferences.allowsContentJavaScript = true
    let browser = WKWebView(frame: .zero, configuration: config)
    browser.navigationDelegate = self
    browser.uiDelegate = self
    browser.allowsBackForwardNavigationGestures = true
    browser.translatesAutoresizingMaskIntoConstraints = false
    webView = browser

    view.addSubview(bar)
    view.addSubview(hintLabel)
    view.addSubview(progressBar)
    view.addSubview(browser)
    view.addSubview(done)
    view.addSubview(footerNote)

    NSLayoutConstraint.activate([
      bar.topAnchor.constraint(equalTo: safe.topAnchor, constant: 4),
      bar.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 8),
      bar.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -8),
      bar.heightAnchor.constraint(equalToConstant: 48),
      hintLabel.topAnchor.constraint(equalTo: bar.bottomAnchor, constant: 2),
      hintLabel.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
      hintLabel.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
      progressBar.topAnchor.constraint(equalTo: hintLabel.bottomAnchor, constant: 8),
      progressBar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      progressBar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      progressBar.heightAnchor.constraint(equalToConstant: 2),
      browser.topAnchor.constraint(equalTo: progressBar.bottomAnchor),
      browser.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      browser.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      browser.bottomAnchor.constraint(equalTo: done.topAnchor, constant: -8),
      done.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
      done.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
      done.heightAnchor.constraint(equalToConstant: 50),
      footerNote.topAnchor.constraint(equalTo: done.bottomAnchor, constant: 8),
      footerNote.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
      footerNote.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
      footerNote.bottomAnchor.constraint(equalTo: safe.bottomAnchor, constant: -8),
    ])

    progressObservation = browser.observe(\.estimatedProgress, options: [.new]) {
      [weak self] webView, _ in
      DispatchQueue.main.async {
        let value = Float(webView.estimatedProgress)
        self?.progressBar.setProgress(value, animated: true)
        self?.progressBar.isHidden = value >= 1.0
      }
    }

    checkExistingSession()
    browser.load(URLRequest(url: Self.startURL))
  }

  override func viewDidDisappear(_ animated: Bool) {
    super.viewDidDisappear(animated)
    if !finished {
      finish(with: nil)
    }
  }

  private func textButton(_ label: String, action: @escaping () -> Void) -> UIButton {
    let button = UIButton(type: .system)
    button.setTitle(label, for: .normal)
    button.setTitleColor(ink, for: .normal)
    button.titleLabel?.font = .systemFont(ofSize: 13)
    button.addAction(UIAction { _ in action() }, for: .touchUpInside)
    return button
  }

  @objc private func onDone() {
    FanqieLoginController.readSessionCookie { [weak self] cookie in
      guard let self, !self.finished else { return }
      if let cookie {
        self.finish(with: cookie)
      } else {
        self.hintLabel.text = "请先完成手机号登录和验证，再点击下方按钮。"
      }
    }
  }

  func finish(with cookie: String?) {
    guard !finished else { return }
    finished = true
    fitTimer?.invalidate()
    fitTimer = nil
    progressObservation?.invalidate()
    progressObservation = nil
    webView?.stopLoading()
    webView?.navigationDelegate = nil
    webView?.uiDelegate = nil
    let callback = onFinish
    onFinish = nil
    let complete: () -> Void = {
      if let callback {
        callback(cookie)
      }
    }
    if presentingViewController != nil {
      dismiss(animated: true, completion: complete)
    } else {
      complete()
    }
  }

  // MARK: 官方域名白名单

  private static func allowed(_ url: URL?) -> Bool {
    guard let url,
          url.scheme?.lowercased() == "https",
          url.user == nil,
          url.password == nil else { return false }
    let host = (url.host ?? "").lowercased()
    return Self.allowedHosts.contains { host == $0 || host.hasSuffix("." + $0) }
  }

  // MARK: WKNavigationDelegate / WKUIDelegate

  func webView(
    _ webView: WKWebView,
    decidePolicyFor navigationAction: WKNavigationAction,
    decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
  ) {
    if let frame = navigationAction.targetFrame, !frame.isMainFrame {
      decisionHandler(.allow)
      return
    }
    // target=_blank 等新窗口：与 Android 一致不弹新窗口。
    guard navigationAction.targetFrame != nil else {
      decisionHandler(.cancel)
      return
    }
    if Self.allowed(navigationAction.request.url) {
      decisionHandler(.allow)
    } else {
      decisionHandler(.cancel)
      hintLabel.text = "已阻止离开官方登录域名。"
    }
  }

  func webView(
    _ webView: WKWebView,
    createWebViewWith configuration: WKWebViewConfiguration,
    for navigationAction: WKNavigationAction,
    windowFeatures: WKWindowFeatures
  ) -> WKWebView? {
    return nil
  }

  func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
    fitViewport(force: false)
    if fitTimer == nil {
      fitTimer = Timer.scheduledTimer(withTimeInterval: 0.7, repeats: true) { [weak self] _ in
        self?.fitViewport(force: false)
      }
    }
  }

  func webView(
    _ webView: WKWebView,
    didFailProvisionalNavigation navigation: WKNavigation!,
    withError error: Error
  ) {
    let ns = error as NSError
    guard ns.domain == NSURLErrorDomain else { return }
    let code = URLError.Code(rawValue: ns.code)
    if code == .cancelled { return }
    if code == .serverCertificateUntrusted || code == .secureConnectionFailed {
      hintLabel.text = "官方页面安全连接失败，请返回后重试。"
    } else {
      hintLabel.text = "官方页面加载失败，请检查网络后重试。"
    }
  }

  // MARK: 版面自适应（只读取页面尺寸指标，不碰输入框 / Cookie / 验证答案）

  private func fitViewport(force: Bool) {
    guard let browser = webView, !finished else { return }
    browser.evaluateJavaScript(Self.viewportScript) { [weak self, weak browser] raw, _ in
      guard let self, let browser, !self.finished,
            let metrics = raw as? [String: Any] else { return }
      let editing = (metrics["editing"] as? Bool) ?? false
      let fit = (metrics["fit"] as? Bool) ?? false
      if !force && (!fit || editing) { return }
      let factor = (metrics["factor"] as? NSNumber)?.doubleValue ?? 1.0
      if factor.isFinite, factor < 0.98 {
        browser.pageZoom = CGFloat(max(factor, 0.1))
      }
      let verification = (metrics["verification"] as? Bool) ?? false
      if force, verification {
        browser.endEditing(true)
      }
      if force, !verification {
        browser.scrollView.setContentOffset(.zero, animated: false)
      }
    }
  }

  private static let viewportScript = #"""
  (() => {
    if (!window.__fqViewport) {
      window.__fqViewport = {sent: 0, seen: 0};
      const editable = el => el instanceof Element &&
        (el.matches('input,textarea') || el.isContentEditable);
      document.addEventListener('focusin', event => {
        if (editable(event.target)) window.__fqViewport.seen = window.__fqViewport.sent;
      }, true);
      document.addEventListener('click', event => {
        if (editable(event.target)) return;
        const path = event.composedPath ? event.composedPath() : [event.target];
        const send = path.find(el => el instanceof Element &&
          /^(发送验证码|获取验证码|重新发送)$/.test((el.textContent || '').replace(/\s+/g, '')));
        if (!send) return;
        if (editable(document.activeElement)) document.activeElement.blur();
        window.__fqViewport.sent++;
      }, true);
    }
    const state = window.__fqViewport;
    const candidates = [...document.querySelectorAll(
      '[id*="captcha"],[class*="captcha"],iframe[src*="captcha"],iframe[src*="verify"],[id*="verify-bar"]')];
    const rects = candidates.map(el => el.getBoundingClientRect())
      .filter(r => r.width > 100 && r.height > 80 && r.bottom > 0 && r.right > 0);
    const width = Math.max(document.documentElement.scrollWidth, document.body ? document.body.scrollWidth : 0,
      ...rects.map(r => r.right + Math.max(0, -r.left)));
    const height = rects.length ? Math.max(...rects.map(r => r.height)) : 0;
    const viewport = window.visualViewport;
    const vw = viewport ? viewport.width : window.innerWidth;
    const vh = viewport ? viewport.height : window.innerHeight;
    const active = document.activeElement;
    const editing = active instanceof Element &&
      (active.matches('input,textarea') || active.isContentEditable);
    const fit = state.sent !== state.seen && !editing;
    state.seen = state.sent;
    return {fit, editing, verification: rects.length > 0 || fit,
      factor: Math.min(1, vw / (width + 16), height > 0 ? vh / (height + 24) : 1)};
  })()
  """#

  // MARK: 会话 Cookie 与退出登录

  private func checkExistingSession() {
    FanqieLoginController.readSessionCookie { [weak self] cookie in
      guard let self, !self.finished else { return }
      if cookie != nil {
        self.hintLabel.text = "已保留上次登录，可直接读取书架。验证时会自动缩放。"
      }
    }
  }

  private static func isFanqieDomain(_ domain: String) -> Bool {
    let normalized = domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
    return normalized == "fanqienovel.com" || normalized.hasSuffix(".fanqienovel.com")
  }

  /// 读取发给 fanqienovel.com 的 Cookie；含 sessionid / sessionid_ss / sid_tt 之一才算已登录。
  static func readSessionCookie(_ completion: @escaping (String?) -> Void) {
    WKWebsiteDataStore.default().httpCookieStore.getAllCookies { cookies in
      let parts = cookies
        .filter { Self.isFanqieDomain($0.domain) && !$0.value.isEmpty }
        .sorted { $0.name < $1.name }
        .map { "\($0.name)=\($0.value)" }
      var header = parts.joined(separator: "; ")
      if header.utf8.count > 12 * 1024 {
        header = ""
      }
      let loggedIn = header.split(separator: ";").contains { part in
        let pair = String(part)
          .trimmingCharacters(in: .whitespaces)
          .split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
        guard pair.count == 2 else { return false }
        let name = String(pair[0]).trimmingCharacters(in: .whitespaces)
        let value = String(pair[1])
        return ["sessionid", "sessionid_ss", "sid_tt"].contains(name) && !value.isEmpty
      }
      let result = loggedIn ? header : nil
      DispatchQueue.main.async { completion(result) }
    }
  }

  /// 退出登录：清空 WKWebView 的 Cookie、缓存、本地存储以及系统 Cookie 存储。
  static func clearSession(_ completion: @escaping () -> Void) {
    let store = WKWebsiteDataStore.default()
    let cookieStore = store.httpCookieStore
    cookieStore.getAllCookies { cookies in
      let group = DispatchGroup()
      for cookie in cookies {
        group.enter()
        cookieStore.delete(cookie) { group.leave() }
      }
      group.notify(queue: .main) {
        store.removeData(
          ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(),
          modifiedSince: Date.distantPast
        ) {
          HTTPCookieStorage.shared.removeCookies(since: Date.distantPast)
          completion()
        }
      }
    }
  }
}