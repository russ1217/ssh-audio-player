import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import '../models/playlist.dart';
import '../models/ssh_config.dart';
import 'database_service.dart';

/// 导出结果：JSON 文本 + 统计信息，供 UI 展示
class PlaylistExportData {
  const PlaylistExportData({
    required this.json,
    required this.playlistCount,
    required this.itemCount,
    this.sshConfigCount = 0,
  });

  final String json;
  final int playlistCount;
  final int itemCount;
  final int sshConfigCount;

  bool get isEmpty => playlistCount == 0 && sshConfigCount == 0;
}

/// 导入结果统计
class PlaylistImportResult {
  const PlaylistImportResult({
    required this.playlistCount,
    required this.itemCount,
    this.sshConfigCount = 0,
    this.skippedSshConfigs = 0,
    this.skippedPlaylists = 0,
    this.skippedItems = 0,
    this.unmatchedSshPlaylists = 0,
    this.importedNames = const [],
  });

  final int playlistCount;
  final int itemCount;
  final int sshConfigCount;
  final int skippedSshConfigs;
  final int skippedPlaylists;
  final int skippedItems;

  /// 快照里的 SSH 服务器在本机配置中找不到对应项，加载前需先添加该服务器
  final int unmatchedSshPlaylists;
  final List<String> importedNames;

  bool get hasSkipped =>
      skippedPlaylists > 0 || skippedItems > 0 || skippedSshConfigs > 0;
}

/// 导入前的文件预览（不写库）
class PlaylistFilePreview {
  const PlaylistFilePreview({
    required this.names,
    required this.itemCount,
    required this.skippedPlaylists,
    required this.skippedItems,
    this.sshConfigNames = const [],
  });

  final List<String> names;
  final int itemCount;
  final int skippedPlaylists;
  final int skippedItems;
  final List<String> sshConfigNames;

  int get playlistCount => names.length;
  int get sshConfigCount => sshConfigNames.length;
  bool get isEmpty => names.isEmpty && sshConfigNames.isEmpty;
}

/// 播放列表 + SSH 服务器配置的 JSON 导出 / 导入
///
/// 导出内容包含 SSH 密码与私钥（用户的完整备份需求），文件为明文，
/// UI 层必须给出"妥善保管备份文件"的安全提示。
/// 导入时按 host + port + username 判定重复，已存在的服务器一律跳过，
/// 不会用备份里的凭据覆盖本机现有配置。
class PlaylistTransferService {
  PlaylistTransferService(this._databaseService, {Uuid? uuid})
      : _uuid = uuid ?? const Uuid();

  final DatabaseService _databaseService;
  final Uuid _uuid;

  /// 文件标记，用于识别本应用导出的文件
  static const String formatTag = 'ssh_audio_player.playlists';
  static const int formatVersion = 1;

  /// 导入文件大小上限，避免误选大文件把内存撑爆
  static const int maxImportBytes = 5 * 1024 * 1024;

  // ========== 导出 ==========

  /// 读取全部已保存播放列表与 SSH 服务器并序列化
  Future<PlaylistExportData> buildExport() async {
    final playlists = await _databaseService.getPlaylists();
    final sshConfigs = await _databaseService.getSSHConfigs();
    final itemCount =
        playlists.fold<int>(0, (sum, playlist) => sum + playlist.items.length);
    debugPrint('📤 导出备份: ${playlists.length} 个列表, $itemCount 首曲目, '
        '${sshConfigs.length} 台 SSH 服务器');
    return PlaylistExportData(
      json: encodePlaylists(playlists, sshConfigs: sshConfigs),
      playlistCount: playlists.length,
      itemCount: itemCount,
      sshConfigCount: sshConfigs.length,
    );
  }

  /// 序列化为带缩进的 JSON，便于用户直接查看
  String encodePlaylists(
    List<Playlist> playlists, {
    List<SSHConfig> sshConfigs = const [],
  }) {
    final includesCredentials = sshConfigs.any((config) =>
        (config.password != null && config.password!.isNotEmpty) ||
        (config.privateKey != null && config.privateKey!.isNotEmpty));

    final data = <String, dynamic>{
      'format': formatTag,
      'formatVersion': formatVersion,
      'exportedAt': DateTime.now().toIso8601String(),
      'playlistCount': playlists.length,
      'itemCount': playlists.fold<int>(0, (sum, p) => sum + p.items.length),
      'sshConfigCount': sshConfigs.length,
      if (includesCredentials) 'includesCredentials': true,
      'playlists': playlists.map(_playlistToJson).toList(),
      if (sshConfigs.isNotEmpty)
        'sshConfigs': sshConfigs.map(_sshConfigToJson).toList(),
    };
    return const JsonEncoder.withIndent('  ').convert(data);
  }

  /// 生成建议的文件名，如 ssh_player_backup_20261211_2015.json
  String buildFileName([DateTime? now]) {
    final time = now ?? DateTime.now();
    String two(int value) => value.toString().padLeft(2, '0');
    final stamp = '${time.year}${two(time.month)}${two(time.day)}'
        '_${two(time.hour)}${two(time.minute)}';
    return 'ssh_player_backup_$stamp.json';
  }

  Map<String, dynamic> _playlistToJson(Playlist playlist) {
    return {
      'name': playlist.name,
      'createdAt': playlist.createdAt.toIso8601String(),
      if (playlist.lastPlayed != null)
        'lastPlayed': playlist.lastPlayed!.toIso8601String(),
      if (playlist.sshConfigSnapshot != null)
        'sshConfigSnapshot': playlist.sshConfigSnapshot,
      'items': playlist.items
          .map((item) => {
                'filePath': item.filePath,
                'fileName': item.fileName,
                'addedAt': item.addedAt.toIso8601String(),
                'sshConfigId': item.sshConfigId,
              })
          .toList(),
    };
  }

  /// 完整导出服务器配置：密码 / 私钥 / 口令一并写入，便于换机直接恢复
  Map<String, dynamic> _sshConfigToJson(SSHConfig config) {
    return {
      'name': config.name,
      'host': config.host,
      'port': config.port,
      'username': config.username,
      'initialPath': config.initialPath,
      if (config.password != null && config.password!.isNotEmpty)
        'password': config.password,
      if (config.privateKey != null && config.privateKey!.isNotEmpty)
        'privateKey': config.privateKey,
      if (config.passphrase != null && config.passphrase!.isNotEmpty)
        'passphrase': config.passphrase,
    };
  }

  // ========== 导入 ==========

  /// 解析文件内容但不写库，用于导入前确认
  PlaylistFilePreview preview(String raw) {
    final decoded = _decode(raw);
    // 与导入逻辑对齐：空列表会被跳过，预览时也不计入
    final withItems =
        decoded.playlists.where((d) => d.items.isNotEmpty).toList();
    if (withItems.isEmpty && decoded.sshConfigs.isEmpty) {
      throw const FormatException('文件中没有可导入的内容');
    }
    return PlaylistFilePreview(
      names: withItems.map((d) => d.name).toList(),
      itemCount: withItems.fold<int>(0, (sum, d) => sum + d.items.length),
      sshConfigNames: decoded.sshConfigs.map((c) => c.name).toList(),
      skippedPlaylists: decoded.skippedPlaylists +
          (decoded.playlists.length - withItems.length),
      skippedItems: decoded.playlists
          .fold<int>(0, (sum, d) => sum + d.skippedItems),
    );
  }

  /// 解析并写入数据库，返回导入统计
  ///
  /// 先导入 SSH 服务器再导入播放列表，保证列表能直接绑定到新导入的配置；
  /// 同名列表自动加 " (导入)" 后缀，已存在的服务器与重复曲目会被跳过。
  Future<PlaylistImportResult> importFromJson(String raw) async {
    final decoded = _decode(raw);
    if (decoded.playlists.isEmpty && decoded.sshConfigs.isEmpty) {
      throw const FormatException('文件中没有可导入的内容');
    }

    // 1. 导入 SSH 服务器（host + port + username 已存在则跳过）
    var sshConfigs = await _databaseService.getSSHConfigs();
    final newConfigs = <SSHConfig>[];
    var skippedSshConfigs = 0;
    for (final draft in decoded.sshConfigs) {
      if (_configExists(sshConfigs, draft) ||
          newConfigs.any((c) => _configMatches(c, draft))) {
        skippedSshConfigs++;
        continue;
      }
      newConfigs.add(draft.toConfig(_uuid.v4()));
    }
    if (newConfigs.isNotEmpty) {
      await _databaseService.addSSHConfigs(newConfigs);
      sshConfigs = [...sshConfigs, ...newConfigs];
    }

    // 2. 导入播放列表
    final existing = await _databaseService.getPlaylists();
    final usedNames = existing.map((p) => p.name).toSet();

    final toAdd = <Playlist>[];
    final importedNames = <String>[];
    var itemCount = 0;
    // 解析阶段就跳过的无效列表先计入总数
    var skippedPlaylists = decoded.skippedPlaylists;
    var skippedItems = 0;
    var unmatchedSshPlaylists = 0;

    for (final draft in decoded.playlists) {
      skippedItems += draft.skippedItems;
      if (draft.items.isEmpty) {
        skippedPlaylists++;
        continue;
      }

      final snapshot = draft.snapshot;
      final looksRemote =
          (snapshot != null && snapshot['host'] is String) ||
              (draft.sshConfigId?.isNotEmpty ?? false);

      String? configId;
      if (looksRemote) {
        final matched = _matchConfig(snapshot, sshConfigs);
        if (matched != null) {
          configId = matched.id;
        } else {
          unmatchedSshPlaylists++;
          configId = (draft.sshConfigId?.isNotEmpty ?? false)
              ? draft.sshConfigId
              : 'imported-${_uuid.v4()}';
        }
      }

      final name = _uniqueName(draft.name, usedNames);
      usedNames.add(name);

      toAdd.add(Playlist(
        id: _uuid.v4(),
        name: name,
        createdAt: draft.createdAt ?? DateTime.now(),
        lastPlayed: draft.lastPlayed,
        sshConfigId: configId,
        sshConfigSnapshot: snapshot,
        items: draft.items
            .map((item) => PlaylistItem(
                  sshConfigId: configId ?? '',
                  filePath: item.filePath,
                  fileName: item.fileName,
                  addedAt: item.addedAt,
                ))
            .toList(),
      ));
      importedNames.add(name);
      itemCount += draft.items.length;
    }

    if (toAdd.isEmpty && decoded.playlists.isNotEmpty) {
      throw const FormatException('文件中的播放列表均没有有效曲目');
    }
    if (toAdd.isNotEmpty) {
      await _databaseService.addPlaylists(toAdd);
    }

    debugPrint('📥 导入备份: ${toAdd.length} 个列表, $itemCount 首曲目, '
        '${newConfigs.length} 台服务器'
        '${skippedSshConfigs > 0 ? ", 跳过 $skippedSshConfigs 台已存在服务器" : ""}'
        '${skippedPlaylists > 0 ? ", 跳过 $skippedPlaylists 个列表" : ""}'
        '${skippedItems > 0 ? ", 跳过 $skippedItems 条曲目" : ""}');

    return PlaylistImportResult(
      playlistCount: toAdd.length,
      itemCount: itemCount,
      sshConfigCount: newConfigs.length,
      skippedSshConfigs: skippedSshConfigs,
      skippedPlaylists: skippedPlaylists,
      skippedItems: skippedItems,
      unmatchedSshPlaylists: unmatchedSshPlaylists,
      importedNames: importedNames,
    );
  }

  /// 按 host + port + username 匹配本机 SSH 配置
  SSHConfig? _matchConfig(
    Map<String, dynamic>? snapshot,
    List<SSHConfig> configs,
  ) {
    if (snapshot == null) return null;
    final host = snapshot['host'];
    final username = snapshot['username'];
    if (host is! String || username is! String) return null;

    final rawPort = snapshot['port'];
    final port = rawPort is int
        ? rawPort
        : int.tryParse(rawPort?.toString() ?? '') ?? 22;

    for (final config in configs) {
      if (config.host == host &&
          config.username == username &&
          config.port == port) {
        return config;
      }
    }
    return null;
  }

  bool _configExists(List<SSHConfig> configs, _SSHConfigDraft draft) {
    return configs.any((config) => _configMatches(config, draft));
  }

  bool _configMatches(SSHConfig config, _SSHConfigDraft draft) {
    return config.host == draft.host &&
        config.username == draft.username &&
        config.port == draft.port;
  }

  String _uniqueName(String base, Set<String> usedNames) {
    final trimmed = base.trim();
    final name = trimmed.isEmpty ? '导入的播放列表' : trimmed;
    if (!usedNames.contains(name)) return name;

    var candidate = '$name (导入)';
    var index = 2;
    while (usedNames.contains(candidate)) {
      candidate = '$name (导入 $index)';
      index++;
    }
    return candidate;
  }

  // ========== 解析 ==========

  _DecodedFile _decode(String raw) {
    var text = raw.trim();
    if (text.startsWith('\uFEFF')) {
      text = text.substring(1).trimLeft();
    }
    if (text.isEmpty) {
      throw const FormatException('文件内容为空');
    }

    dynamic decoded;
    try {
      decoded = jsonDecode(text);
    } on FormatException catch (e) {
      throw FormatException('不是合法的 JSON 文件：${e.message}');
    }

    var rawPlaylists = const <dynamic>[];
    var rawSshConfigs = const <dynamic>[];

    if (decoded is List) {
      // 兼容直接导出的播放列表数组
      rawPlaylists = decoded;
    } else if (decoded is Map) {
      final map = Map<String, dynamic>.from(decoded);
      final format = map['format'];
      if (format != null && format != formatTag) {
        throw FormatException('不是本应用导出的播放列表文件（format=$format）');
      }
      final playlists = map['playlists'];
      final sshConfigs = map['sshConfigs'];
      if (playlists is! List && sshConfigs is! List) {
        throw const FormatException('文件缺少 playlists 字段');
      }
      if (playlists is List) rawPlaylists = playlists;
      if (sshConfigs is List) rawSshConfigs = sshConfigs;
    } else {
      throw const FormatException('无法识别的文件格式');
    }

    final drafts = <_PlaylistDraft>[];
    var skippedPlaylists = 0;
    for (final rawPlaylist in rawPlaylists) {
      final draft = _decodePlaylist(rawPlaylist);
      if (draft == null) {
        skippedPlaylists++;
        continue;
      }
      drafts.add(draft);
    }

    final configDrafts = <_SSHConfigDraft>[];
    var skippedSshConfigs = 0;
    for (final rawConfig in rawSshConfigs) {
      final draft = _decodeSSHConfig(rawConfig);
      if (draft == null) {
        skippedSshConfigs++;
        continue;
      }
      configDrafts.add(draft);
    }

    return _DecodedFile(
      playlists: drafts,
      sshConfigs: configDrafts,
      skippedPlaylists: skippedPlaylists,
      skippedSshConfigs: skippedSshConfigs,
    );
  }

  _PlaylistDraft? _decodePlaylist(dynamic raw) {
    if (raw is! Map) return null;
    final map = Map<String, dynamic>.from(raw);

    final rawItems = map['items'];
    if (rawItems is! List) return null;

    final items = <_ItemDraft>[];
    final seenPaths = <String>{};
    var skippedItems = 0;

    for (final rawItem in rawItems) {
      if (rawItem is! Map) {
        skippedItems++;
        continue;
      }
      final itemMap = Map<String, dynamic>.from(rawItem);
      final rawPath = itemMap['filePath'];
      if (rawPath is! String || rawPath.trim().isEmpty) {
        skippedItems++;
        continue;
      }
      final filePath = rawPath.trim();
      if (!seenPaths.add(filePath)) {
        // 同一文件重复出现，只保留第一条
        skippedItems++;
        continue;
      }

      final rawName = itemMap['fileName'];
      final fileName = rawName is String && rawName.trim().isNotEmpty
          ? rawName.trim()
          : p.basename(filePath);

      items.add(_ItemDraft(
        filePath: filePath,
        fileName: fileName,
        addedAt: _parseDate(itemMap['addedAt']) ?? DateTime.now(),
      ));
    }

    final rawSnapshot = map['sshConfigSnapshot'];
    final snapshot =
        rawSnapshot is Map ? Map<String, dynamic>.from(rawSnapshot) : null;

    final rawName = map['name'];
    return _PlaylistDraft(
      name: rawName is String ? rawName : '',
      createdAt: _parseDate(map['createdAt']),
      lastPlayed: _parseDate(map['lastPlayed']),
      sshConfigId: map['sshConfigId'] is String
          ? map['sshConfigId'] as String
          : null,
      snapshot: snapshot,
      items: items,
      skippedItems: skippedItems,
    );
  }

  _SSHConfigDraft? _decodeSSHConfig(dynamic raw) {
    if (raw is! Map) return null;
    final map = Map<String, dynamic>.from(raw);

    final rawHost = map['host'];
    final rawUsername = map['username'];
    if (rawHost is! String || rawHost.trim().isEmpty) return null;
    if (rawUsername is! String || rawUsername.trim().isEmpty) return null;

    final host = rawHost.trim();
    final username = rawUsername.trim();

    final rawPort = map['port'];
    var port = rawPort is int
        ? rawPort
        : int.tryParse(rawPort?.toString() ?? '') ?? 22;
    if (port <= 0 || port > 65535) port = 22;

    final rawName = map['name'];
    final name = rawName is String && rawName.trim().isNotEmpty
        ? rawName.trim()
        : '$username@$host';

    final rawInitialPath = map['initialPath'];
    final initialPath =
        rawInitialPath is String && rawInitialPath.isNotEmpty
            ? rawInitialPath
            : '/';

    return _SSHConfigDraft(
      name: name,
      host: host,
      port: port,
      username: username,
      password: _asNonEmptyString(map['password']),
      privateKey: _asNonEmptyString(map['privateKey']),
      passphrase: _asNonEmptyString(map['passphrase']),
      initialPath: initialPath,
    );
  }

  String? _asNonEmptyString(dynamic value) {
    if (value is! String || value.isEmpty) return null;
    return value;
  }

  DateTime? _parseDate(dynamic value) {
    if (value is! String || value.isEmpty) return null;
    return DateTime.tryParse(value);
  }
}

class _DecodedFile {
  _DecodedFile({
    required this.playlists,
    required this.sshConfigs,
    required this.skippedPlaylists,
    required this.skippedSshConfigs,
  });

  final List<_PlaylistDraft> playlists;
  final List<_SSHConfigDraft> sshConfigs;
  final int skippedPlaylists;
  final int skippedSshConfigs;
}

class _PlaylistDraft {
  _PlaylistDraft({
    required this.name,
    required this.createdAt,
    required this.lastPlayed,
    required this.sshConfigId,
    required this.snapshot,
    required this.items,
    required this.skippedItems,
  });

  final String name;
  final DateTime? createdAt;
  final DateTime? lastPlayed;
  final String? sshConfigId;
  final Map<String, dynamic>? snapshot;
  final List<_ItemDraft> items;
  final int skippedItems;
}

class _SSHConfigDraft {
  const _SSHConfigDraft({
    required this.name,
    required this.host,
    required this.port,
    required this.username,
    required this.password,
    required this.privateKey,
    required this.passphrase,
    required this.initialPath,
  });

  final String name;
  final String host;
  final int port;
  final String username;
  final String? password;
  final String? privateKey;
  final String? passphrase;
  final String initialPath;

  SSHConfig toConfig(String id) {
    return SSHConfig(
      id: id,
      name: name,
      host: host,
      port: port,
      username: username,
      password: password,
      privateKey: privateKey,
      passphrase: passphrase,
      initialPath: initialPath,
    );
  }
}

class _ItemDraft {
  const _ItemDraft({
    required this.filePath,
    required this.fileName,
    required this.addedAt,
  });

  final String filePath;
  final String fileName;
  final DateTime addedAt;
}
