// GitHub 加速镜像下载器
//
// 国内网络直连 github.com 下载 release 资产往往很慢甚至超时。
// 这里并发探测多个 GitHub 加速镜像，自动选用最快且可用的一个下载，
// 下载失败则按速度依次回退；全部镜像都失败时回退到调用方给的兜底下载器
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
        await _downloadFollowingRedirect(c.mirror + url, dest);
        logger.d('update downloaded via ${c.mirror} (${c.ms}ms)');
        return;
      } catch (e) {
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
  /// 用 stream 写文件，避免把几十 MB 的安装包整个读进内存。
  Future<void> _downloadFollowingRedirect(String url, String dest) async {
    final client = http.Client();
    try {
      Uri current = Uri.parse(url);
      for (var redirect = 0; redirect <= 5; redirect++) {
        final rsp = await client
            .send(http.Request('GET', current))
            .timeout(const Duration(seconds: 30));
        final code = rsp.statusCode;
        if (code >= 300 &&
            code < 400 &&
            rsp.headers['location'] != null) {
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
        await rsp.stream.pipe(file.openWrite());
        // 第三方镜像偶尔会返回 HTML 错误页但仍是 HTTP 200。
        // release 资产最少也有数 MB，太小就视为失败，触发回退到下一个镜像。
        final written = await file.length();
        if (written < 1024 * 1024) {
          await file.delete();
          throw Exception('suspicious download size $written');
        }
        return;
      }
      throw Exception('too many redirects');
    } finally {
      client.close();
    }
  }
}
