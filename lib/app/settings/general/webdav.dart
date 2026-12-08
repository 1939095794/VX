// Copyright (C) 2026 5V Network LLC <5vnetwork@proton.me>
//
// This program is free software: you can redistribute it and/or modify
// it under the terms of the GNU General Public License as published by
// the Free Software Foundation, either version 3 of the License, or
// (at your option) any later version.

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:gap/gap.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:provider/provider.dart';
import 'package:vx/app/outbound/outbounds_bloc.dart';
import 'package:vx/main.dart';
import 'package:vx/utils/backup_service.dart';
import 'package:vx/utils/logger.dart';
import 'package:vx/utils/webdav_client.dart';

/// A standalone WebDAV backup page. Credentials are stored in secure storage
/// so they are never written to plain-text preferences.
class WebDavBackupPage extends StatefulWidget {
  const WebDavBackupPage({super.key});

  @override
  State<WebDavBackupPage> createState() => _WebDavBackupPageState();
}

class _WebDavBackupPageState extends State<WebDavBackupPage> {
  static const _kUrl = 'webdav.url';
  static const _kUser = 'webdav.username';
  static const _kPass = 'webdav.password';

  final _urlController = TextEditingController();
  final _userController = TextEditingController();
  final _passController = TextEditingController();

  bool _obscure = true;
  bool _busy = false;
  List<String> _backups = [];
  String? _status;

  @override
  void initState() {
    super.initState();
    final storage = context.read<FlutterSecureStorage>();
    Future.wait([
      storage.read(key: _kUrl),
      storage.read(key: _kUser),
      storage.read(key: _kPass),
    ]).then((values) {
      if (!mounted) return;
      setState(() {
        _urlController.text = values[0] ?? '';
        _userController.text = values[1] ?? '';
        _passController.text = values[2] ?? '';
      });
      if (_urlController.text.isNotEmpty) _refreshList();
    });
  }

  @override
  void dispose() {
    _urlController.dispose();
    _userController.dispose();
    _passController.dispose();
    super.dispose();
  }

  WebDavClient _client() => WebDavClient(
    baseUrl: _urlController.text.trim(),
    username: _userController.text.trim(),
    password: _passController.text,
  );

  Future<void> _save() async {
    final storage = context.read<FlutterSecureStorage>();
    await storage.write(key: _kUrl, value: _urlController.text.trim());
    await storage.write(key: _kUser, value: _userController.text.trim());
    await storage.write(key: _kPass, value: _passController.text);
  }

  void _setBusy(bool value) {
    if (mounted) setState(() => _busy = value);
  }

  void _setStatus(String message) {
    if (mounted) setState(() => _status = message);
  }

  Future<void> _run(Future<void> Function() action) async {
    if (_busy) return;
    _setBusy(true);
    try {
      await action();
    } catch (e) {
      logger.e('WebDAV operation failed', error: e);
      _setStatus('操作失败：$e');
      snack('操作失败：$e');
    } finally {
      _setBusy(false);
    }
  }

  Future<void> _refreshList() async {
    if (_urlController.text.trim().isEmpty) return;
    try {
      final names = await _client().listBackups();
      if (mounted) setState(() => _backups = names);
    } catch (e) {
      logger.e('list WebDAV backups failed', error: e);
    }
  }

  Future<void> _test() => _run(() async {
    await _client().testConnection();
    _setStatus('连接成功');
    snack('WebDAV 连接成功');
  });

  Future<void> _upload() => _run(() async {
    await _save();
    final backupService = context.read<BackupSerevice>();
    final dir = await getApplicationDocumentsDirectory();
    final name =
        'vx_backup_${DateTime.now().toIso8601String().replaceAll(':', '-')}.db';
    final localPath = p.join(dir.path, name);
    await backupService.saveLocalBackup(localPath);
    final bytes = await File(localPath).readAsBytes();
    try {
      await _client().uploadFile(name, bytes);
    } finally {
      if (await File(localPath).exists()) await File(localPath).delete();
    }
    _setStatus('已上传：$name');
    snack('备份已上传到 WebDAV');
    await _refreshList();
  });

  Future<void> _download(String name) => _run(() async {
    final bytes = await _client().downloadFile(name);
    final dir = await getApplicationDocumentsDirectory();
    final localPath = p.join(dir.path, 'webdav_$name');
    await File(localPath).writeAsBytes(bytes);

    final appState = App.of(context);
    final outBloc = context.read<OutboundBloc>();
    await context.read<BackupSerevice>().restoreFromLocalBackup(localPath);
    if (await File(localPath).exists()) await File(localPath).delete();
    appState?.rebuildAllChildren();
    outBloc.add(InitialEvent());
    _setStatus('已恢复：$name');
    snack('已从 WebDAV 恢复备份');
  });

  Widget _field(TextEditingController c, String label, {bool obscure = false}) {
    return TextField(
      controller: c,
      obscureText: obscure && _obscure,
      autocorrect: false,
      enableSuggestions: false,
      decoration: InputDecoration(
        labelText: label,
        border: const OutlineInputBorder(),
        suffixIcon: obscure
            ? IconButton(
                icon: Icon(_obscure ? Icons.visibility : Icons.visibility_off),
                onPressed: () => setState(() => _obscure = !_obscure),
              )
            : null,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('WebDAV 备份')),
      body: SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Text(
                '填写 WebDAV 目录地址（含末尾斜杠）、账号与密码。'
                '备份以 .db 文件形式上传到该目录；恢复时会替换当前数据库，请先做好本地备份。',
              ),
              const Gap(16),
              _field(_urlController, 'WebDAV 地址，如 https://dav.example.com/vx/'),
              const Gap(12),
              _field(_userController, '用户名'),
              const Gap(12),
              _field(_passController, '密码', obscure: true),
              const Gap(12),
              Row(
                children: [
                  Expanded(
                    child: FilledButton.tonal(
                      onPressed: _busy ? null : _test,
                      child: const Text('测试连接'),
                    ),
                  ),
                  const Gap(10),
                  Expanded(
                    child: FilledButton.tonal(
                      onPressed: _busy ? null : _save,
                      child: const Text('仅保存'),
                    ),
                  ),
                ],
              ),
              const Gap(20),
              const Text('备份操作', style: TextStyle(fontSize: 18)),
              const Gap(10),
              FilledButton(
                onPressed: _busy ? null : _upload,
                child: const Text('上传备份到 WebDAV'),
              ),
              const Gap(10),
              OutlinedButton.icon(
                onPressed: _busy ? null : () => _run(_refreshList),
                icon: const Icon(Icons.refresh),
                label: const Text('刷新列表'),
              ),
              if (_status != null) ...[
                const Gap(12),
                Text(_status!, style: const TextStyle(color: Colors.green)),
              ],
              const Gap(20),
              const Text('服务器上的备份', style: TextStyle(fontSize: 18)),
              const Gap(10),
              if (_backups.isEmpty)
                const Text('暂无备份（或尚未配置地址）')
              else
                ..._backups.map(
                  (name) => Card(
                    child: ListTile(
                      leading: const Icon(Icons.storage),
                      title: Text(name),
                      trailing: FilledButton.tonal(
                        onPressed: _busy ? null : () => _download(name),
                        child: const Text('恢复'),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
