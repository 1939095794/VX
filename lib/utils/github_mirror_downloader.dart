// GitHub 加速镜像下载器
//
// 国内网络直连 github.com 下载 release 资产往往很慢甚至超时。
// 这里并发探测多个 GitHub 加速镜像，自动选用最快且可用的一个下载；
// 下载过程中实时监控速度，若某个镜像太慢或卡住，自动中断并切换到下一个
// 更快的镜像；全部镜像都失败时回退到调用方给的兜底下载器
// （原本的 Downloader：先直连，失败再走 App 节点代理）。
//
// 镜像只是 URL 前缀代理：把完整的 github.com 下载链接拼在后面即可。
// 镜像是第三方服务，可能随时失效，因此运行时探测 + 回退是必须的，
// 不能写死某一个。
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:vx/utils/logger.dart';

class GithubMirrorDownloader {
  /// 所有镜像都不可用时的兜底下载器（原来的 Downloader.download）
  final Future<void> Function(String url, String dest) fallback;

  GithubMirrorDownloader({required this.fallback});

  /// 候选镜像前缀。ghfast.top / gh-proxy.com 国内可用性较好排前面，
  /// 其余作为备选，探测阶段会自动跳过不可用/超时的镜像。
  static const _mirrors = [
    'https://ghfast.top/',
    'https://gh-proxy.com/',
    'https://ghproxy.net/',
    'https://gh.llkk.cc/',
  ];

  // —— 下载中测速切换参数 ——
  /// 前 6 秒宽限期不判断速度，避免连接建立阶段误判
  static const _graceMs = 6000;
  /// 每 3 秒统计一次下载速度
  static const _windowMs = 3000;
  /// 平均速度低于 50KB/s 视为太慢，切换镜像
  static const _minSpeedBps = 50 * 1024;
  /// 单个数据块间隔超过 15 秒视为卡住，切换镜像
  static const _stallTimeout = Duration(seconds: 15);
  /// release 资产最少也有数 MB，太小视为镜像返回了 HTML 错误页
  static const _minValidBytes = 1024 * 1024;

  Future<void> download(String url, String dest) async {
    // 并发探测，拿到每个镜像的响应耗时（毫秒）；-1 表示不可用
    final probes = await Future.wait<int>(
      _mirrors.map((m) => _probe(m + url)),
    );

    final available = <({String mirror, int ms})>[];
    for (var i = 0; i < _mirrors.length; i++) {
      if (probes[i] >= 0) {
        available.add((mirror: _mirrors[i], ms: probes[i]));
      }
    }
    // 快的优先
    available.sort((a, b) => a.ms.compareTo(b.ms));

    if (available.isEmpty) {
      logger.d('no available github mirror, fallback to default downloader');
      return await fallback(url, dest);
    }

    for (final c in available) {
      try {
        await _downloadFollowingRedirect(c.mirror + url, dest, c.mirror);
        logger.d('update downloaded via ${c.mirror} (${c.ms}ms)');
        return;
      } catch (e) {
        // 失败、太慢、卡住都会走到这里，自动尝试下一个镜像
        logger.d('github mirror ${c.mirror} failed: $e');
      }
    }

    // 所有镜像都失败，走原来的下载链路
    logger.d('all github mirrors failed, fallback to default downloader');
    await fallback(url, dest);
  }

  /// 轻量 HEAD 探测：只在可用（2xx/3xx）时返回耗时，否则 -1
  Future<int> _probe(String url) async {
    final sw = Stopwatch()..start();
    try {
      final r = await http
          .head(Uri.parse(url))
          .timeout(const Duration(seconds: 6));
      sw.stop();
      if (r.statusCode >= 200 && r.statusCode < 400) {
        return sw.elapsedMilliseconds;
      }
    } catch (_) {
      // 超时 / SSL / 连接失败都视为不可用
    }
    return -1;
  }

  /// 真正下载，手动跟随 302（release 资产会重定向到对象存储）。
  /// 用 stream 写文件，避免把几十 MB 的安装包整个读进内存；
  /// 同时实时监控速度，太慢或卡住就抛异常让调用方切换镜像。
  Future<void> _downloadFollowingRedirect(
    String url,
    String dest,
    String label,
  ) async {
    final client = http.Client();
    try {
      Uri current = Uri.parse(url);
      for (var redirect = 0; redirect <= 5; redirect++) {
        final rsp = await client
            .send(http.Request('GET', current))
            .timeout(const Duration(seconds: 30));
        final code = rsp.statusCode;
        if (code >= 300 && code < 400 && rsp.headers['location'] != null) {
          final next = current.resolveUri(Uri.parse(rsp.headers['location']!));
          await rsp.stream.drain<void>();
          current = next;
          continue;
        }
        if (code != 200) {
          await rsp.stream.drain<void>();
          throw Exception('HTTP $code');
        }

        final file = File(dest);
        await file.parent.create(recursive: true);
        final sink = file.openWrite();
        final sw = Stopwatch()..start();
        var total = 0;
        var windowBytes = 0;
        var windowStart = 0;
        var tooSlow = false;

        try {
          // timeout 保证「长时间没有新数据块」也会抛异常，即卡住也能切换
          await for (final chunk in rsp.stream.timeout(_stallTimeout)) {
            sink.add(chunk);
            total += chunk.length;
            final now = sw.elapsedMilliseconds;

            // 宽限期内不计入测速窗口
            if (now < _graceMs) continue;
            if (windowStart == 0) {
              windowStart = now;
              windowBytes = 0;
            }
            windowBytes += chunk.length;
            final elapsed = now - windowStart;
            if (elapsed >= _windowMs) {
              final bps = windowBytes * 1000.0 / elapsed;
              if (bps < _minSpeedBps) {
                logger.d(
                  '$label too slow (${(bps / 1024).toStringAsFixed(0)}KB/s), '
                  'switching mirror',
                );
                tooSlow = true;
                break;
              }
              windowBytes = 0;
              windowStart = now;
            }
          }
        } finally {
          await sink.close();
        }

        if (tooSlow) {
          await file.delete();
          throw Exception('too slow');
        }
        if (total < _minValidBytes) {
          await file.delete();
          throw Exception('suspicious download size $total');
        }
        return;
      }
      throw Exception('too many redirects');
    } finally {
      client.close();
    }
  }
}
