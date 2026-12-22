import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';
import 'package:path_provider/path_provider.dart';

import 'app_log.dart';
import 'desktop_media.dart';
import 'platform_channel.dart';

/// 是否运行在 iOS 原生 App 里。
bool get isIOSNative => !kIsWeb && Platform.isIOS;

/// iOS 端的进程内平台适配器。
///
/// 架构与 Windows 的 `desktop_platform.dart` 相同：用 Dart 侧
/// `PlatformChannels` 接管原本只有 Android 才有的 `fqapp/*` 方法通道，
/// 做不到的部分（系统朗读、阅读亮度、分享、文件选择、锁屏媒体控制）
/// 转发给 `ios/Runner/AppDelegate.swift` 里的 `FqIosBridge`
/// （通道 `fqapp/ios_bridge` 以及同名原生通道）。
///
/// 本适配器负责：
/// - `fqapp/native_player`：听书 / 真人讲书音频（media_kit + 解密回环会话）；
/// - `fqapp/library_backup`：备份导出 / 恢复（saveBackup、openBackup）与番茄书架 / 阅读
///   历史的采集快照（storeFanqieCapture、latestFanqieCapture、storeFanqieCapturePart、
///   readFanqieCapturePart、exportFanqieCapture，与 Windows 版同一套落盘格式）；
/// - `fqapp/local_books`：导入本地 TXT / EPUB；
/// - `fqapp/downloads`：整本 TXT 导出；
/// - `fqapp/fanqie_account`：转发原生通道（Swift 的 `FanqieLoginController`，WKWebView 官方登录）；
/// - 其余渠道：照旧走原生通道；纯 Android 渠道返回空实现或缺失异常。
class IosPlatform {
  IosPlatform._();
  static final IosPlatform instance = IosPlatform._();

  static const _bridge = MethodChannel('fqapp/ios_bridge');
  static const _playerEvents = 'fqapp/native_player/events';

  final _events = <String, StreamController<dynamic>>{};
  final _players = <int, _IosAudioPlayer>{};
  int _nextId = 1;
  bool _initialized = false;

  /// 由 `AppEventChannel` 调用：自家事件走本地广播流，其余交给原生 EventChannel
  /// （目前只有 `fqapp/system_tts_events`、`fqapp/reader/events`）。
  Stream<dynamic> events(String name) {
    if (name == _playerEvents) {
      return (_events[name] ??= StreamController<dynamic>.broadcast()).stream;
    }
    return EventChannel(name).receiveBroadcastStream();
  }

  void _emit(String name, dynamic event) => _events[name]?.add(event);

  Future<void> initialize() async {
    if (_initialized || !isIOSNative) return;
    _initialized = true;
    // iOS 走随包链接的 libmpv（media_kit_libs_ios_audio）。
    MediaKit.ensureInitialized();
    PlatformChannels.invoke = invoke;
    PlatformChannels.events = events;
    _bridge.setMethodCallHandler(_handleBridgeCall);
  }

  /// Swift 桥回调：锁屏 / 耳机远程按键转发给 `NativePlayer` 的回调契约。
  Future<dynamic> _handleBridgeCall(MethodCall call) async {
    final handler = PlatformChannels.callbacks['fqapp/native_player'];
    switch (call.method) {
      case 'remoteAction':
        final raw = call.arguments;
        final action = raw is Map ? raw['action'] as String? : null;
        if (action != null) {
          await handler?.call(
            MethodCall('onNotificationAction', {'action': action}),
          );
        }
      case 'becomingNoisy':
        await handler?.call(const MethodCall('onAudioBecomingNoisy'));
    }
    return null;
  }

  Future<dynamic> invoke(
    String channel,
    String method,
    dynamic arguments,
  ) async {
    final args = arguments is Map ? arguments : const <dynamic, dynamic>{};
    switch (channel) {
      case 'fqapp/native_player':
        return _nativePlayer(method, args);
      case 'fqapp/library_backup':
        return _backup(method, args);
      case 'fqapp/local_books':
        if (method == 'pickBookFile') return _pickBook();
      case 'fqapp/downloads':
        if (method == 'saveText') return _saveText(args);
      case 'fqapp/eink-refresh':
        return false;
      case 'fqapp/volume-key':
      case 'fqapp/fair_memory':
        return null;
      case 'fqapp/reader':
      case 'fqapp/share':
      case 'fqapp/system_tts':
      case 'fqapp/player_system_ui':
      case 'fqapp/fanqie_account':
        // 番茄官方登录（WKWebView，Swift 侧 FanqieLoginController）与其余原生通道。
        return MethodChannel(channel).invokeMethod(method, arguments);
    }
    throw MissingPluginException('$channel/$method');
  }

  // ---------------------------------------------------------------- player

  Future<dynamic> _nativePlayer(String method, Map args) async {
    if (method == 'create') {
      final id = _nextId++;
      final host = _IosAudioPlayer(
        id,
        (event) => _emit(_playerEvents, event),
      );
      _players[id] = host;
      unawaited(
        host.open(
          args['cdnUrl'] as String? ?? '',
          args['keyHex'] as String? ?? '',
          startMs: (args['startPositionMs'] as num?)?.toInt(),
        ),
      );
      return {'playerId': id};
    }
    if (method == 'setKeepScreenOn') {
      try {
        await _bridge.invokeMethod('setIdleTimerDisabled', {
          'on': args['on'] == true,
        });
      } catch (_) {}
      return null;
    }
    if (method == 'startListenForeground') {
      try {
        await _bridge.invokeMethod('setNowPlaying', {
          'title': args['title'] as String? ?? '',
          'episode': args['episode'] as String? ?? '',
          'coverUrl': args['coverUrl'] as String? ?? '',
          'playing': args['playing'] == true,
          'hasPrev': args['hasPrev'] == true,
          'hasNext': args['hasNext'] == true,
          'positionMs': (args['positionMs'] as num?)?.toInt() ?? 0,
          'durationMs': (args['durationMs'] as num?)?.toInt() ?? 0,
          'speed': (args['speed'] as num?)?.toDouble() ?? 1.0,
        });
      } catch (_) {}
      return null;
    }
    if (method == 'stopListenForeground') {
      try {
        await _bridge.invokeMethod('clearNowPlaying');
      } catch (_) {}
      return null;
    }
    final id = (args['id'] as num?)?.toInt();
    final host = _players[id];
    if (method == 'dispose') {
      _players.remove(id);
      await host?.dispose();
      return null;
    }
    if (host == null) {
      throw PlatformException(code: 'player_closed', message: '播放器已关闭');
    }
    await host.command(method, args);
    return null;
  }

  // ------------------------------------------------------- backup / files

  Future<dynamic> _backup(String method, Map args) async {
    switch (method) {
      case 'saveBackup':
        return _saveBytes(
          args['name'] as String? ?? 'fqapp-backup.json',
          args['bytes'] as Uint8List? ?? Uint8List(0),
        );
      case 'openBackup':
        final picked = await _pickFile(const ['json']);
        if (picked == null) return null;
        if (picked.bytes.length > 128 * 1024 * 1024) {
          throw PlatformException(code: 'file_size', message: '备份文件过大');
        }
        return picked.bytes;
      case 'storeFanqieCapture':
        // 番茄书架 / 阅读历史的采集快照（分卷原样落盘在 Application Support）。
        final root = await _captureDirectory();
        final temp = File('${root.path}/latest.tmp');
        await temp.writeAsBytes(args['bytes'] as Uint8List, flush: true);
        await temp.rename('${root.path}/latest.json');
        return true;
      case 'latestFanqieCapture':
        final file = File('${(await _captureDirectory()).path}/latest.json');
        return await file.exists() ? file.readAsBytes() : null;
      case 'storeFanqieCapturePart':
        final root = await _captureDirectory();
        final random = Random.secure();
        final suffix = List.generate(
          12,
          (_) => random.nextInt(16).toRadixString(16),
        ).join();
        final name =
            'part-${DateTime.now().microsecondsSinceEpoch}-$suffix.json';
        await File(
          '${root.path}/$name',
        ).writeAsBytes(args['bytes'] as Uint8List, flush: true);
        return name;
      case 'readFanqieCapturePart':
        final name = args['name'] as String;
        if (!_validPart(name)) {
          throw PlatformException(code: 'invalid_part', message: '分卷名称无效');
        }
        final file = File('${(await _captureDirectory()).path}/$name');
        return await file.exists() ? file.readAsBytes() : null;
      case 'exportFanqieCapture':
        final root = await _captureDirectory();
        final archive = Archive();
        final bytes = args['bytes'] as Uint8List;
        archive.addFile(ArchiveFile('capture.json', bytes.length, bytes));
        for (final name in (args['parts'] as List).cast<String>().toSet()) {
          if (!_validPart(name)) {
            throw PlatformException(code: 'invalid_part');
          }
          final part = await File('${root.path}/$name').readAsBytes();
          archive.addFile(ArchiveFile(name, part.length, part));
        }
        return await _saveBytes(
          args['name'] as String? ?? 'fanqie-library.zip',
          Uint8List.fromList(ZipEncoder().encode(archive)),
        );
    }
    throw MissingPluginException('fqapp/library_backup/$method');
  }

  Future<Directory> _captureDirectory() async {
    final root = await getApplicationSupportDirectory();
    return Directory('${root.path}/fanqie_capture').create(recursive: true);
  }

  bool _validPart(String name) =>
      RegExp(r'^part-[0-9]+-[a-fA-F0-9-]+\.json$').hasMatch(name);

  Future<Map<String, Object>> _saveText(Map args) async {
    final name = args['fileName'] as String? ?? 'book.txt';
    final text = args['text'] as String? ?? '';
    final saved = await _saveBytes(name, Uint8List.fromList(utf8.encode(text)));
    if (!saved) {
      throw PlatformException(code: 'cancelled', message: '已取消保存');
    }
    return {'path': '「文件」App / $name', 'public': true};
  }

  Future<bool> _saveBytes(String name, Uint8List bytes) async {
    final dir = await getTemporaryDirectory();
    final safe = _safeName(name);
    final file = File('${dir.path}${Platform.pathSeparator}$safe');
    await file.writeAsBytes(bytes, flush: true);
    try {
      final saved = await _bridge.invokeMethod<bool>('saveFile', {
        'path': file.path,
        'name': safe,
      });
      return saved == true;
    } on PlatformException {
      return false;
    } catch (error, stack) {
      AppLog.w('ios-platform', 'saveFile failed', error: error, stack: stack);
      return false;
    } finally {
      try {
        await file.delete();
      } catch (_) {}
    }
  }

  Future<Map<String, dynamic>?> _pickBook() async {
    final picked = await _pickFile(const ['txt', 'epub']);
    if (picked == null) return null;
    if (picked.bytes.length > 32 * 1024 * 1024) {
      throw PlatformException(code: 'file_size', message: '书籍不能超过 32 MB');
    }
    return {
      'name': picked.name,
      'bytes': picked.bytes,
      'byteLength': picked.bytes.length,
      if (picked.name.toLowerCase().endsWith('.txt'))
        'text': await _decodeText(picked.bytes),
    };
  }

  Future<({String name, Uint8List bytes})?> _pickFile(
    List<String> extensions,
  ) async {
    final Map<String, dynamic>? picked;
    try {
      picked = await _bridge.invokeMapMethod<String, dynamic>('pickFile', {
        'extensions': extensions,
      });
    } on PlatformException {
      return null;
    }
    if (picked == null) return null;
    final path = picked['path'] as String?;
    if (path == null || path.isEmpty) return null;
    final bytes = await File(path).readAsBytes();
    return (name: picked['name'] as String? ?? 'file', bytes: bytes);
  }

  /// TXT 解码：UTF-16 BOM → UTF-8 → 交 Swift 用 GB18030 兜底（对齐 Windows 的
  /// `MultiByteToWideChar(54936)`，只是 iOS 不能调 kernel32）。
  Future<String> _decodeText(Uint8List bytes) async {
    if (bytes.length >= 2 &&
        ((bytes[0] == 255 && bytes[1] == 254) ||
            (bytes[0] == 254 && bytes[1] == 255))) {
      final little = bytes[0] == 255;
      return String.fromCharCodes([
        for (var i = 2; i + 1 < bytes.length; i += 2)
          little ? bytes[i] | bytes[i + 1] << 8 : bytes[i] << 8 | bytes[i + 1],
      ]);
    }
    try {
      return utf8.decode(bytes).replaceFirst(RegExp('^\uFEFF'), '');
    } on FormatException {
      final decoded = await _bridge.invokeMethod<String>('decodeText', bytes);
      if (decoded == null) throw const FormatException('无法识别 TXT 编码');
      return decoded.replaceFirst(RegExp('^\uFEFF'), '');
    }
  }

  String _safeName(String name) =>
      name.replaceAll(RegExp(r'[<>:"/\\|?*\x00-\x1f]'), '_');
}

/// 听书 / 真人讲书用的纯音频播放器：与 Windows 的 `_DesktopPlayer` 相同的
/// 事件契约（playerId / type / value），但不需要 `VideoController`。
class _IosAudioPlayer {
  _IosAudioPlayer(this.id, this.emit) {
    void event(String type, dynamic value) {
      if (!disposed) emit({'playerId': id, 'type': type, 'value': value});
    }

    subscriptions.addAll([
      player.stream.position.listen((v) => event('position', v.inMilliseconds)),
      player.stream.duration.listen((v) => event('duration', v.inMilliseconds)),
      player.stream.playing.listen((v) {
        AppLog.d('ios-player', 'id=$id playing=$v');
        event('playing', v);
      }),
      player.stream.buffering.listen((v) => event('buffering', v)),
      player.stream.completed.listen((v) => event('completed', v)),
      player.stream.error.listen(
        (_) => event('error', {'message': '媒体播放失败，请重试或切换清晰度'}),
      ),
    ]);
  }

  final int id;
  final void Function(Map<String, dynamic>) emit;
  final player = Player();
  final subscriptions = <StreamSubscription<dynamic>>[];
  final ready = Completer<void>();
  DesktopMedia? media;
  bool disposed = false;

  Future<void> open(String url, String key, {int? startMs}) async {
    ready.future.ignore();
    try {
      var playbackUrl = url;
      if (key.isNotEmpty) {
        // 加密音频：Rust 核心在 127.0.0.1 开一个能力链接，解密后按 Range 输出。
        final session = await DesktopMedia.open(url, key);
        if (disposed) {
          session.close();
          return;
        }
        media = session;
        playbackUrl = session.url;
      }
      if (disposed) return;
      await player.open(Media(playbackUrl), play: false);
      AppLog.d('ios-player', 'id=$id opened paused');
      if (disposed) return;
      if (startMs != null && startMs > 0) {
        await player.seek(Duration(milliseconds: startMs));
      }
      if (disposed) return;
      ready.complete();
      emit({'playerId': id, 'type': 'created', 'value': id});
    } catch (error) {
      if (!ready.isCompleted) ready.completeError(StateError('无法打开媒体'));
      final value = desktopOpenFailure(id, error);
      if (!disposed) {
        emit({'playerId': id, 'type': 'error', 'value': value});
      }
      media?.close();
      media = null;
    }
  }

  Future<void> command(String method, Map args) async {
    await ready.future;
    if (disposed) return;
    AppLog.d('ios-player', 'id=$id command=$method');
    switch (method) {
      case 'play':
        await player.play();
        emit({'playerId': id, 'type': 'playWhenReady', 'value': true});
      case 'pause':
        await player.pause();
        emit({'playerId': id, 'type': 'playWhenReady', 'value': false});
      case 'seek':
        await player.seek(
          Duration(milliseconds: (args['positionMs'] as num).toInt()),
        );
      case 'setRate':
        await player.setRate((args['rate'] as num).toDouble());
      case 'setVolume':
        await player.setVolume(
          (args['volume'] as num).toDouble().clamp(0, 1) * 100,
        );
      default:
        // 悬浮窗、解码器偏好等仅 Android 存在的命令：静默忽略。
        return;
    }
  }

  Future<void> dispose() async {
    if (disposed) return;
    disposed = true;
    for (final subscription in subscriptions) {
      await subscription.cancel();
    }
    await player.dispose();
    media?.close();
    media = null;
  }
}