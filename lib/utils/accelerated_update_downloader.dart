// [ad-free fork] 分片并发 + 进度通知 + 后台下载 + 加速地址优选/低速自动切换下载器
import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:http/http.dart' as http;
import 'package:vx/utils/download.dart';
import 'package:vx/utils/logger.dart';

/// 一次更新的实时进度快照
class UpdateProgress {
  final int received;
  final int total;
  final double speedBytesPerSec;
  final String mirrorLabel;
  final int activeChunks;

  const UpdateProgress({
    required this.received,
    required this.total,
    required this.speedBytesPerSec,
    required this.mirrorLabel,
    required this.activeChunks,
  });

  double get percent => total > 0 ? (received / total).clamp(0.0, 1.0) : 0.0;
}

class _Mirror {
  final String label;
  final String prefix;
  double scoreBytesPerSec = 0;
  int failures = 0;

  _Mirror(this.label, this.prefix);

  String apply(String url) => prefix.isEmpty ? url : prefix + url;
}

/// 连接多加速镜像的 Range 分片并发下载器。
///
/// 实现要点：
/// 1. 先用 HEAD/短范围测速对每个地址打分，优选最快地址；
/// 2. 把文件切成多个 Range 分片并发写入随机访问文件，
///    分片支持独立重试和断点续传（已完成区间写 .parts 标记文件）；
/// 3. 持续统计滚动速度，低于阈值或连续出错时自动切换到下一个优选地址；
/// 4. Android 前台服务常驻通知实时显示百分比/速度/节点，退到后台或锁屏仍继续下载；
/// 5. 若所有镜像都不可用，回退到 VX 原有 Downloader（直连 + 内核代理兜底）。
class AcceleratedUpdateDownloader extends ChangeNotifier {
  static const int _chunkSize = 2 * 1024 * 1024; // 2 MiB
  static const int _maxConcurrency = 6;
  static const int _probeBytes = 256 * 1024; // 256 KiB 测速样本
  static const double _minAcceptableSpeed = 40 * 1024; // 40 KiB/s

  final Downloader fallbackDownloader;
  final FlutterLocalNotificationsPlugin notifications;
  final int notificationId;

  AcceleratedUpdateDownloader({
    required this.fallbackDownloader,
    required this.notifications,
    this.notificationId = 908172635,
  });

  UpdateProgress? _progress;
  UpdateProgress? get progress => _progress;
  bool _active = false;
  bool get isActive => _active;

  static final List<_Mirror> _mirrors = [
    _Mirror('GitHub 官方', ''),
    _Mirror('gh-proxy', 'https://gh-proxy.com/'),
    _Mirror('cdn.gh-proxy', 'https://cdn.gh-proxy.com/'),
    _Mirror('ghproxy.net', 'https://ghproxy.net/'),
  ];

  http.Client _client = http.Client();
  int _committedBytes = 0;
  bool _foregroundStarted = false;
  String _lastNotificationText = '';
  DateTime _lastNotificationAt = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime _lastSpeedCheck = DateTime.fromMillisecondsSinceEpoch(0);
  int _speedWindowBytes = 0;
  double _smoothedSpeed = 0;
  _Mirror? _currentMirror;
  int _switchCount = 0;
  bool _cancelled = false;

  Future<void> cancel() async {
    _cancelled = true;
    _client.close();
    _client = http.Client();
    await _stopForeground();
  }

  Future<void> download(String url, String dest) async {
    if (Platform.isAndroid) {
      await _requestAndroidPermissions();
    }
    _cancelled = false;
    _active = true;
    _committedBytes = 0;
    _switchCount = 0;
    _smoothedSpeed = 0;
    _speedWindowBytes = 0;
    _progress = null;
    _notify(null);
    for (final m in _mirrors) {
      m.failures = 0;
      m.scoreBytesPerSec = 0;
    }
    final destFile = File(dest);
    final partsFile = File('$dest.parts');

    try {
      await destFile.parent.create(recursive: true);
      // 删除上次遗留的不完整目标文件（只保留有 .parts 校验的续传文件）
      if (destFile.existsSync() && !partsFile.existsSync()) {
        await destFile.delete();
      }

      final head = await _probeHead(url);
      if (head == null) {
        throw const HttpException('无法获取更新文件信息');
      }
      final total = head.contentLength;
      final supportsRange = head.supportsRange;
      logger.i('update download: total=$total supportsRange=$supportsRange url=$url');

      if (supportsRange && total > 0) {
        final ranked = await _rankMirrors(url);
        try {
          await _runChunked(url, destFile, partsFile, total, ranked);
          if (destFile.existsSync() && destFile.lengthSync() == total) {
            if (partsFile.existsSync()) await partsFile.delete();
            return;
          }
        } catch (e, s) {
          logger.w('chunked update download failed, falling back', error: e, stackTrace: s);
          if (partsFile.existsSync()) await partsFile.delete();
          if (destFile.existsSync()) await destFile.delete();
        }
      }

      // 分片不可用或镜像全失败时，回退到 VX 原有下载器（直连 + 内核代理）
      logger.w('update download: falling back to standard Downloader');
      await _stopForeground();
      _updateProgress(UpdateProgress(
        received: 0,
        total: total,
        speedBytesPerSec: 0,
        mirrorLabel: '直连/代理',
        activeChunks: 1,
      ));
      _client.close();
      _client = http.Client();
      await fallbackDownloader.download(url, dest);
    } catch (e, s) {
      logger.e('accelerated update download failed', error: e, stackTrace: s);
      rethrow;
    } finally {
      await _stopForeground();
      _active = false;
      if (_cancelled) {
        _progress = null;
      }
      notifyListeners();
    }
  }

  Future<_HeadInfo?> _probeHead(String url) async {
    for (final mirror in _mirrors) {
      try {
        final rsp = await _client
            .head(Uri.parse(mirror.apply(url)))
            .timeout(const Duration(seconds: 12));
        if (rsp.statusCode == 200 || rsp.statusCode == 206) {
          final len = int.tryParse(rsp.headers['content-length'] ?? '');
          if (len != null && len > 0) {
            final accept = rsp.headers['accept-ranges']?.toLowerCase() ?? '';
            return _HeadInfo(
              contentLength: len,
              supportsRange: accept.contains('bytes') || rsp.statusCode == 206,
            );
          }
        }
      } catch (e) {
        logger.d('update HEAD failed via ${mirror.label}: $e');
      }
    }
    return null;
  }

  /// 对每个加速地址做一次 256 KiB 小范围测速，按速度排序
  Future<List<_Mirror>> _rankMirrors(String url) async {
    final futures = <Future<void>>[];
    for (final mirror in _mirrors) {
      futures.add(() async {
        final sw = Stopwatch()..start();
        try {
          final rsp = await _client
              .send(
                http.Request('GET', Uri.parse(mirror.apply(url)))
                  ..headers['Range'] = 'bytes=0-${_probeBytes - 1}',
              )
              .timeout(const Duration(seconds: 10));
          if (rsp.statusCode != 206) {
            mirror.failures++;
            await rsp.stream.drain<void>();
            return;
          }
          final bytes = await rsp.stream.fold<int>(0, (sum, chunk) => sum + chunk.length);
          sw.stop();
          if (bytes >= _probeBytes / 2 && sw.elapsedMilliseconds > 0) {
            mirror.scoreBytesPerSec = bytes * 1000 / sw.elapsedMilliseconds;
            logger.i('update mirror ${mirror.label}: ${(mirror.scoreBytesPerSec / 1024).toStringAsFixed(0)} KiB/s');
          } else {
            mirror.failures++;
          }
        } catch (e) {
          mirror.failures++;
          logger.d('update probe failed ${mirror.label}: $e');
        }
      }());
    }
    await Future.wait(futures);
    final ok = _mirrors.where((m) => m.failures == 0).toList()
      ..sort((a, b) => b.scoreBytesPerSec.compareTo(a.scoreBytesPerSec));
    final bad = _mirrors.where((m) => m.failures > 0).toList()
      ..sort((a, b) => a.failures.compareTo(b.failures));
    return [...ok, ...bad];
  }

  Future<void> _runChunked(
    String url,
    File destFile,
    File partsFile,
    int total,
    List<_Mirror> ranked,
  ) async {
    final chunkCount = max(1, (total / _chunkSize).ceil());
    final done = <int>{};
    if (partsFile.existsSync()) {
      final content = await partsFile.readAsString();
      for (final token in content.split(',')) {
        final idx = int.tryParse(token.trim());
        if (idx != null && idx >= 0 && idx < chunkCount) done.add(idx);
      }
    }
    if (destFile.existsSync() && destFile.lengthSync() != total) {
      // 大小不匹配（版本变了），清空重新下载
      done.clear();
      await destFile.delete();
    }
    if (!destFile.existsSync()) {
      await destFile.create(recursive: true);
      final raf = await destFile.open(mode: FileMode.writeOnly);
      try {
        await raf.truncate(total);
      } finally {
        await raf.close();
      }
    }
    _committedBytes = 0;
    for (final idx in done) {
      final start = idx * _chunkSize;
      final end = min(start + _chunkSize, total);
      _committedBytes += end - start;
    }
    if (done.length == chunkCount) {
      if (partsFile.existsSync()) await partsFile.delete();
      return;
    }

    _currentMirror = ranked.first;
    _smoothedSpeed = _currentMirror!.scoreBytesPerSec;
    _speedWindowBytes = 0;
    _lastSpeedCheck = DateTime.now();
    await _startForeground(total, done.length, chunkCount, _currentMirror!.label);

    final pending = <int>[
      for (var i = 0; i < chunkCount; i++)
        if (!done.contains(i)) i,
    ];
    final lock = _AsyncLock(pending.length);
    final workers = <Future<void>>[];
    final workerCount = min(_maxConcurrency, pending.length);

    for (var w = 0; w < workerCount; w++) {
      workers.add(() async {
        while (!_cancelled) {
          final index = lock.nextIndex();
          if (index == null) return;
          final start = index * _chunkSize;
          final end = min(start + _chunkSize, total) - 1;
          await _downloadChunk(
            url: url,
            ranked: ranked,
            start: start,
            end: end,
            total: total,
            chunkIndex: index,
            destFile: destFile,
            partsFile: partsFile,
            done: done,
            lock: lock,
          );
          // 低速检测：若在冷却期后整体速度低于阈值，自动切换到下一个加速地址
          await _maybeSwitchMirror(total, ranked, done.length, chunkCount);
        }
      }());
    }
    await Future.wait(workers);

    if (_cancelled) return;
    if (done.length != chunkCount) {
      throw HttpException('更新下载不完整 (${done.length}/$chunkCount)');
    }
    // 拼接各分片独立 .part 临时文件到最终目标文件，避免并发写同一文件的指针串写
    await _assembleChunks(destFile, chunkCount, total);
    // 校验实际文件大小，防止镜像返回假数据
    if (destFile.lengthSync() != total) {
      throw HttpException('更新文件大小校验失败');
    }
  }

  Future<void> _assembleChunks(File destFile, int chunkCount, int total) async {
    final raf = await destFile.open(mode: FileMode.writeOnly);
    try {
      await raf.truncate(total);
      var offset = 0;
      for (var i = 0; i < chunkCount; i++) {
        final partFile = File('${destFile.path}.part.$i');
        final expected = min(_chunkSize, total - offset);
        if (!partFile.existsSync() || partFile.lengthSync() != expected) {
          throw HttpException('分片 $i 数据缺失，无法拼接');
        }
        final bytes = await partFile.readAsBytes();
        await raf.setPosition(offset);
        await raf.writeFrom(bytes);
        offset += expected;
        await partFile.delete();
      }
      await raf.flush();
    } finally {
      await raf.close();
    }
  }

  Future<void> _downloadChunk({
    required String url,
    required List<_Mirror> ranked,
    required int start,
    required int end,
    required int total,
    required int chunkIndex,
    required File destFile,
    required File partsFile,
    required Set<int> done,
    required _AsyncLock lock,
  }) async {
    const maxRetries = 4;
    final expected = end - start + 1;
    var chunkCounted = 0;
    for (var attempt = 0; attempt < maxRetries && !_cancelled; attempt++) {
      final mirror = _chooseMirror(ranked, attempt);
      _currentMirror = mirror;
      try {
        final req = http.Request('GET', Uri.parse(mirror.apply(url)))
          ..headers['Range'] = 'bytes=$start-$end';
        final streamed = await _client
            .send(req)
            .timeout(const Duration(seconds: 25));
        if (streamed.statusCode != 206) {
          await streamed.stream.drain<void>();
          throw HttpException('镜像 ${mirror.label} 不支持 Range: ${streamed.statusCode}');
        }
        // 每个分片写独立 .part 临时文件，互不干扰，全部完成后再顺序拼接
        final partFile = File('${destFile.path}.part.$chunkIndex');
        if (partFile.existsSync()) await partFile.delete();
        final raf = await partFile.open(mode: FileMode.writeOnly);
        var written = 0;
        try {
          await for (final chunk in streamed.stream) {
            if (_cancelled) {
              return;
            }
            final n = chunk.length;
            if (written + n > expected) {
              throw HttpException('镜像 ${mirror.label} 返回超出 Range 的数据');
            }
            await raf.writeFrom(chunk);
            written += n;
            _committedBytes += n;
            chunkCounted += n;
            _speedWindowBytes += n;
            _report(total);
          }
          if (written != expected) {
            throw HttpException('镜像 ${mirror.label} 分片长度不足 ($written/$expected)');
          }
          await raf.flush();
        } finally {
          await raf.close();
        }
        if (partFile.lengthSync() != expected) {
          throw HttpException('分片 $chunkIndex 落盘长度校验失败');
        }
        await lock.run(() async {
          done.add(chunkIndex);
          await partsFile.writeAsString(done.join(','));
        });
        mirror.failures = 0;
        _report(total);
        return;
      } catch (e) {
        _committedBytes -= chunkCounted;
        mirror.failures++;
        logger.d('update chunk $chunkIndex via ${mirror.label} failed (attempt $attempt): $e');
      }
    }
    throw HttpException('分片 $chunkIndex 多次重试后仍失败');
  }

  _Mirror _chooseMirror(List<_Mirror> ranked, int attempt) {
    final usable = ranked.where((m) => m.failures < 3).toList();
    final pool = usable.isEmpty ? ranked : usable;
    if (attempt == 0 && _currentMirror != null && pool.contains(_currentMirror)) {
      return _currentMirror!;
    }
    // 优先选速度高且失败少的地址
    final sorted = [...pool]
      ..sort((a, b) {
        final fa = a.failures * 1000000.0;
        final fb = b.failures * 1000000.0;
        return (b.scoreBytesPerSec - fb).compareTo(a.scoreBytesPerSec - fa);
      });
    return sorted[min(attempt, sorted.length - 1)];
  }

  Future<void> _maybeSwitchMirror(
    int total,
    List<_Mirror> ranked,
    int chunksDone,
    int chunkCount,
  ) async {
    final now = DateTime.now();
    final elapsed = now.difference(_lastSpeedCheck).inMilliseconds;
    if (elapsed < 3000) return;
    final instant = _speedWindowBytes * 1000 / elapsed;
    _smoothedSpeed = _smoothedSpeed * 0.4 + instant * 0.6;
    _speedWindowBytes = 0;
    _lastSpeedCheck = now;

    // 速度低于阈值，且当前 mirror 不是最优，则切换到排名下一个健康地址
    if (_smoothedSpeed < _minAcceptableSpeed && _switchCount < ranked.length * 2) {
      final ordered = [...ranked]
        ..sort((a, b) => b.scoreBytesPerSec.compareTo(a.scoreBytesPerSec));
      final idx = ordered.indexOf(_currentMirror!);
      if (idx >= 0 && idx + 1 < ordered.length) {
        final next = ordered[idx + 1];
        _currentMirror = next;
        _switchCount++;
        logger.w('update speed low (${(_smoothedSpeed / 1024).toStringAsFixed(1)} KiB/s), switch to ${next.label}');
        await _startForeground(total, chunksDone, chunkCount, next.label);
      }
    } else if (_currentMirror != null) {
      _currentMirror!.scoreBytesPerSec =
          _smoothedSpeed > 0 ? _smoothedSpeed : _currentMirror!.scoreBytesPerSec;
    }
    _report(total);
  }

  void _report(int total) {
    _updateProgress(UpdateProgress(
      received: min(_committedBytes, total),
      total: total,
      speedBytesPerSec: _smoothedSpeed,
      mirrorLabel: _currentMirror?.label ?? '优选中',
      activeChunks: _maxConcurrency,
    ));
  }

  void _updateProgress(UpdateProgress next) {
    _progress = next;
    if (Platform.isAndroid && _foregroundStarted) {
      _pushNotification(next);
    }
    notifyListeners();
  }

  void _notify(UpdateProgress? p) {
    _progress = p;
    notifyListeners();
  }

  Future<void> _requestAndroidPermissions() async {
    final plugin = notifications
        .resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>();
    if (plugin == null) return;
    try {
      await plugin.createNotificationChannel(
        const AndroidNotificationChannel(
          'vx_update_channel',
          '应用更新下载',
          description: '后台分片下载应用更新包',
          importance: Importance.low,
          showBadge: false,
          playSound: false,
          enableVibration: false,
        ),
      );
    } catch (e) {
      logger.d('create update notification channel: $e');
    }
    try {
      await plugin.requestNotificationsPermission();
      await plugin.requestExactAlarmsPermission();
    } catch (e) {
      logger.d('notification permission request: $e');
    }
    try {
      await plugin.startForegroundService(
        id: notificationId,
        title: 'VX 正在下载新版本',
        body: '准备下载更新',
        notificationDetails: const AndroidNotificationDetails(
          'vx_update_channel',
          '应用更新下载',
          channelDescription: '后台分片下载应用更新包',
          importance: Importance.low,
          priority: Priority.low,
          ongoing: true,
          onlyAlertOnce: true,
          showProgress: true,
          playSound: false,
          enableVibration: false,
        ),
        payload: 'vx_update',
        foregroundServiceTypes: const {
          AndroidServiceForegroundType.foregroundServiceTypeDataSync,
        },
      );
      _foregroundStarted = true;
    } catch (e) {
      logger.d('startForegroundService: $e');
    }
  }

  Future<void> _startForeground(
    int total,
    int chunksDone,
    int chunkCount,
    String mirrorLabel,
  ) async {
    if (!Platform.isAndroid) return;
    if (!_foregroundStarted) {
      await _requestAndroidPermissions();
    }
    _progress = UpdateProgress(
      received: min(_committedBytes, total),
      total: total,
      speedBytesPerSec: _smoothedSpeed,
      mirrorLabel: mirrorLabel,
      activeChunks: min(_maxConcurrency, max(1, chunkCount - chunksDone)),
    );
    notifyListeners();
    _pushNotification(_progress!);
  }

  void _pushNotification(UpdateProgress p) {
    final now = DateTime.now();
    if (now.difference(_lastNotificationAt).inMilliseconds < 1000) return;
    final percent = (p.percent * 100).toStringAsFixed(0);
    final speed = p.speedBytesPerSec >= 1024 * 1024
        ? '${(p.speedBytesPerSec / 1024 / 1024).toStringAsFixed(1)} MB/s'
        : '${(p.speedBytesPerSec / 1024).toStringAsFixed(0)} KB/s';
    final text = '$percent% · $speed · ${p.mirrorLabel}';
    if (text == _lastNotificationText) return;
    _lastNotificationText = text;
    _lastNotificationAt = now;
    notifications.show(
      id: notificationId,
      title: 'VX 正在下载新版本',
      body: text,
      notificationDetails: NotificationDetails(
        android: AndroidNotificationDetails(
          'vx_update_channel',
          '应用更新下载',
          channelDescription: '后台分片下载应用更新包',
          importance: Importance.low,
          priority: Priority.low,
          ongoing: true,
          onlyAlertOnce: true,
          showProgress: true,
          maxProgress: 100,
          progress: (p.percent * 100).round(),
          indeterminate: false,
          playSound: false,
          enableVibration: false,
        ),
      ),
      payload: 'vx_update',
    );
  }

  Future<void> _stopForeground() async {
    if (!Platform.isAndroid) return;
    try {
    await notifications.cancel(id: notificationId);
    } catch (_) {}
    if (_foregroundStarted) {
      try {
        await notifications
            .resolvePlatformSpecificImplementation<
                AndroidFlutterLocalNotificationsPlugin>()
            ?.stopForegroundService();
      } catch (_) {}
      _foregroundStarted = false;
    }
    _lastNotificationText = '';
  }
}

class _HeadInfo {
  final int contentLength;
  final bool supportsRange;
  const _HeadInfo({required this.contentLength, required this.supportsRange});
}

class _AsyncLock {
  int _cursor = 0;
  Future<void> _tail = Future.value();

  _AsyncLock(this._total);
  final int _total;

  int? nextIndex() {
    if (_cursor >= _total) return null;
    return _cursor++;
  }

  Future<void> run(Future<void> Function() action) {
    final next = _tail.then((_) => action());
    _tail = next.catchError((_) {});
    return next;
  }
}
