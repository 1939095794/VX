// Copyright (C) 2026 5V Network LLC <5vnetwork@proton.me>
//
// This program is free software: you can redistribute it and/or modify
// it under the terms of the GNU General Public License as published by
// the Free Software Foundation, either version 3 of the License, or
// (at your option) any later version.

import 'dart:convert';

import 'package:http/http.dart' as http;

/// A minimal WebDAV client sufficient for uploading/list/downloading backup
/// files. Uses HTTP Basic auth, which is what most WebDAV servers accept.
class WebDavException implements Exception {
  final String message;
  final int? statusCode;

  WebDavException(this.message, {this.statusCode});

  @override
  String toString() =>
      statusCode == null ? 'WebDAV: $message' : 'WebDAV $statusCode: $message';
}

class WebDavClient {
  WebDavClient({
    required this.baseUrl,
    required this.username,
    required this.password,
  });

  /// Full URL of the directory that holds backups, e.g.
  /// https://dav.example.com/vx-backups/
  final String baseUrl;
  final String username;
  final String password;

  final http.Client _httpClient = http.Client();

  Map<String, String> get _authHeaders => {
    'Authorization': 'Basic ${base64Encode(utf8.encode('$username:$password'))}',
  };

  Uri _uri([String path = '']) {
    final base = baseUrl.endsWith('/') ? baseUrl : '$baseUrl/';
    return Uri.parse('$base$path');
  }

  Future<http.StreamedResponse> _send(
    String method,
    Uri uri, {
    Map<String, String>? extraHeaders,
    List<int>? body,
  }) async {
    final request = http.Request(method, uri);
    request.headers.addAll(_authHeaders);
    if (extraHeaders != null) request.headers.addAll(extraHeaders);
    if (body != null) request.bodyBytes = body;
    return _httpClient.send(request);
  }

  /// Verifies that the directory is reachable and credentials are accepted.
  /// A successful WebDAV PROPFIND returns 207 (or 200 on some servers).
  Future<void> testConnection() async {
    final resp = await _send(
      'PROPFIND',
      _uri(),
      extraHeaders: {'Depth': '0'},
    );
    await resp.stream.drain();
    final code = resp.statusCode;
    if (code != 200 && code != 207) {
      throw WebDavException('连接失败，请检查地址与账号密码', statusCode: code);
    }
  }

  /// Uploads [bytes] to [fileName] inside the configured directory.
  Future<void> uploadFile(String fileName, List<int> bytes) async {
    final resp = await _send('PUT', _uri(fileName), body: bytes);
    await resp.stream.drain();
    final code = resp.statusCode;
    if (code < 200 || code >= 300) {
      throw WebDavException('上传失败', statusCode: code);
    }
  }

  /// Downloads the file with the given name. Returns its raw bytes.
  Future<List<int>> downloadFile(String fileName) async {
    final resp = await _send('GET', _uri(fileName));
    final bytes = await resp.stream.toBytes();
    final code = resp.statusCode;
    if (code < 200 || code >= 300) {
      throw WebDavException('下载失败', statusCode: code);
    }
    return bytes;
  }

  /// Lists backup file names (.db) in the configured directory, newest first.
  /// Filenames produced by this app are ISO timestamps, so lexical descending
  /// order matches chronological order.
  Future<List<String>> listBackups() async {
    final resp = await _send(
      'PROPFIND',
      _uri(),
      extraHeaders: {'Depth': '1'},
    );
    final body = await resp.stream.bytesToString();
    final code = resp.statusCode;
    if (code != 200 && code != 207) {
      throw WebDavException('列目录失败', statusCode: code);
    }

    final names = <String>[];
    final href = RegExp(r'<(?:\w+:)?href>([^<]*)</(?:\w+:)?href>');
    for (final match in href.allMatches(body)) {
      var value = match.group(1) ?? '';
      value = value.split('?').first;
      var name = Uri.decodeComponent(value.split('/').last);
      if (name.endsWith('.db')) names.add(name);
    }
    names.sort((a, b) => b.compareTo(a));
    return names;
  }
}
