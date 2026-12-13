import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';
import '../models/playlist.dart';
import '../models/ssh_config.dart';

class DatabaseService {
  static const _sshConfigsKey = 'ssh_configs';
  static const _playlistsKey = 'playlists';
  static const _playHistoryKey = 'play_history';
  static const _currentPlaylistKey = 'current_playlist';
  // ✅ 修改：使用播放列表ID作为前缀，支持每个列表独立记录
  static const _lastPlayedPositionPrefix = 'last_played_position_';

  SharedPreferences? _prefs;

  Future<SharedPreferences> get prefs async {
    _prefs ??= await SharedPreferences.getInstance();
    return _prefs!;
  }

  // ========== SSH 配置 CRUD ==========

  Future<List<SSHConfig>> getSSHConfigs() async {
    final prefs = await this.prefs;
    final data = prefs.getStringList(_sshConfigsKey) ?? [];
    return data
        .map((e) => SSHConfig.fromMap(jsonDecode(e) as Map<String, dynamic>))
        .toList();
  }

  Future<void> insertSSHConfig(SSHConfig config) async {
    final configs = await getSSHConfigs();
    final index = configs.indexWhere((c) => c.id == config.id);
    if (index >= 0) {
      configs[index] = config;
    } else {
      configs.add(config);
    }
    await _saveSSHConfigs(configs);
  }

  Future<void> updateSSHConfig(SSHConfig config) async {
    final configs = await getSSHConfigs();
    final index = configs.indexWhere((c) => c.id == config.id);
    if (index >= 0) {
      configs[index] = config;
      await _saveSSHConfigs(configs);
    }
  }

  Future<void> deleteSSHConfig(String id) async {
    final configs = await getSSHConfigs();
    configs.removeWhere((c) => c.id == id);
    await _saveSSHConfigs(configs);
  }

  /// 批量导入 SSH 配置（导入功能使用，一次写入避免多次读写）
  Future<void> addSSHConfigs(List<SSHConfig> configs) async {
    if (configs.isEmpty) return;
    final existing = await getSSHConfigs();
    final ids = existing.map((c) => c.id).toSet();
    existing.addAll(configs.where((c) => !ids.contains(c.id)));
    await _saveSSHConfigs(existing);
  }

  Future<void> _saveSSHConfigs(List<SSHConfig> configs) async {
    final prefs = await this.prefs;
    await prefs.setStringList(
      _sshConfigsKey,
      configs.map((c) => jsonEncode(c.toMap())).toList(),
    );
  }

  // ========== 播放列表 CRUD ==========

  Future<List<Playlist>> getPlaylists() async {
    final prefs = await this.prefs;
    final data = prefs.getStringList(_playlistsKey) ?? [];
    return data
        .map((e) => Playlist.fromMap(jsonDecode(e) as Map<String, dynamic>))
        .toList();
  }

  Future<Playlist> createPlaylist(String name) async {
    final playlists = await getPlaylists();
    final playlist = Playlist(
      // ✅ 用 UUID 避免同一毫秒内连续创建时生成重复 ID
      id: const Uuid().v4(),
      name: name,
      createdAt: DateTime.now(),
      items: [],
    );
    playlists.add(playlist);
    await _savePlaylists(playlists);
    return playlist;
  }

  Future<void> deletePlaylist(String id) async {
    final playlists = await getPlaylists();
    playlists.removeWhere((p) => p.id == id);
    await _savePlaylists(playlists);
  }

  Future<void> updatePlaylistName(String id, String name) async {
    final playlists = await getPlaylists();
    final index = playlists.indexWhere((p) => p.id == id);
    if (index >= 0) {
      playlists[index] = playlists[index].copyWith(name: name);
      await _savePlaylists(playlists);
    }
  }

  /// 批量导入播放列表（导入功能使用，一次写入避免多次读写）
  Future<void> addPlaylists(List<Playlist> playlists) async {
    if (playlists.isEmpty) return;
    final existing = await getPlaylists();
    existing.addAll(playlists);
    await _savePlaylists(existing);
  }

  Future<void> _savePlaylists(List<Playlist> playlists) async {
    final prefs = await this.prefs;
    await prefs.setStringList(
      _playlistsKey,
      playlists.map((p) => jsonEncode(p.toMap())).toList(),
    );
  }

  /// 更新播放列表的 SSH 配置信息
  Future<void> updatePlaylistSSHConfig(String playlistId, String sshConfigId, Map<String, dynamic> sshConfigSnapshot) async {
    final playlists = await getPlaylists();
    final index = playlists.indexWhere((p) => p.id == playlistId);
    if (index >= 0) {
      playlists[index] = playlists[index].copyWith(
        sshConfigId: sshConfigId,
        sshConfigSnapshot: sshConfigSnapshot,
      );
      await _savePlaylists(playlists);
    }
  }

  /// 获取播放列表及其关联的 SSH 配置
  Future<Map<String, dynamic>> getPlaylistWithSSHConfig(String playlistId) async {
    final playlists = await getPlaylists();
    final playlist = playlists.firstWhere(
      (p) => p.id == playlistId,
      orElse: () => Playlist(
        id: '',
        name: '',
        createdAt: DateTime.now(),
        items: [],
      ),
    );

    return {
      'playlist': playlist,
      'sshConfigId': playlist.sshConfigId,
      'sshConfigSnapshot': playlist.sshConfigSnapshot,
    };
  }

  // ========== 播放列表项 CRUD ==========

  Future<List<PlaylistItem>> getPlaylistItems(String playlistId) async {
    final playlists = await getPlaylists();
    final playlist = playlists.firstWhere(
      (p) => p.id == playlistId,
      orElse: () => Playlist(
        id: '',
        name: '',
        createdAt: DateTime.now(),
        items: [],
      ),
    );
    return playlist.items;
  }

  Future<void> addPlaylistItem(String playlistId, PlaylistItem item) async {
    final playlists = await getPlaylists();
    final index = playlists.indexWhere((p) => p.id == playlistId);
    if (index >= 0) {
      playlists[index] = playlists[index].copyWith(
        items: [...playlists[index].items, item],
      );
      await _savePlaylists(playlists);
    }
  }

  Future<void> addPlaylistItems(String playlistId, List<PlaylistItem> items) async {
    final playlists = await getPlaylists();
    final index = playlists.indexWhere((p) => p.id == playlistId);
    if (index >= 0) {
      playlists[index] = playlists[index].copyWith(
        items: [...playlists[index].items, ...items],
      );
      await _savePlaylists(playlists);
    }
  }

  /// 从播放列表中移除指定文件
  ///
  /// ✅ 旧实现把 [itemId] 当作 sshConfigId 过滤，会把同一服务器的所有曲目一起删掉。
  /// 现改为按文件路径精确删除。
  Future<void> removePlaylistItem(String playlistId, String filePath) async {
    final playlists = await getPlaylists();
    final index = playlists.indexWhere((p) => p.id == playlistId);
    if (index >= 0) {
      final updatedItems =
          playlists[index].items.where((i) => i.filePath != filePath).toList();
      playlists[index] = playlists[index].copyWith(items: updatedItems);
      await _savePlaylists(playlists);
    }
  }

  Future<void> reorderPlaylistItem(String playlistId, int oldIndex, int newIndex) async {
    final playlists = await getPlaylists();
    final index = playlists.indexWhere((p) => p.id == playlistId);
    if (index >= 0) {
      final items = List<PlaylistItem>.from(playlists[index].items);
      if (oldIndex < items.length && newIndex < items.length) {
        final item = items.removeAt(oldIndex);
        items.insert(newIndex, item);
        playlists[index] = playlists[index].copyWith(items: items);
        await _savePlaylists(playlists);
      }
    }
  }

  // ========== 当前播放列表（内存中） ==========

  Future<void> saveCurrentPlaylist(List<Map<String, dynamic>> playlist) async {
    final prefs = await this.prefs;
    await prefs.setString(_currentPlaylistKey, jsonEncode(playlist));
  }

  Future<List<Map<String, dynamic>>> getCurrentPlaylist() async {
    final prefs = await this.prefs;
    final data = prefs.getString(_currentPlaylistKey);
    if (data == null) return [];
    final list = jsonDecode(data) as List<dynamic>;
    return list.map((e) => e as Map<String, dynamic>).toList();
  }

  // ========== 播放历史 ==========

  Future<void> addPlayHistory({
    required String sshConfigId,
    required String filePath,
    required String fileName,
    int position = 0,
    int? duration,
  }) async {
    final prefs = await this.prefs;
    final history = prefs.getStringList(_playHistoryKey) ?? [];
    final entry = jsonEncode({
      'sshConfigId': sshConfigId,
      'filePath': filePath,
      'fileName': fileName,
      'playedAt': DateTime.now().toIso8601String(),
      'position': position,
      'duration': duration,
    });
    history.insert(0, entry);
    // 只保留最近 100 条
    if (history.length > 100) {
      history.removeRange(100, history.length);
    }
    await prefs.setStringList(_playHistoryKey, history);
  }

  Future<List<Map<String, dynamic>>> getPlayHistory({int limit = 50}) async {
    final prefs = await this.prefs;
    final history = prefs.getStringList(_playHistoryKey) ?? [];
    return history
        .take(limit)
        .map((e) => jsonDecode(e) as Map<String, dynamic>)
        .toList();
  }

  Future<void> clearPlayHistory() async {
    final prefs = await this.prefs;
    await prefs.remove(_playHistoryKey);
  }

  // ========== 上次播放位置保存和恢复 ==========

  /// 保存指定播放列表的上次播放位置
  Future<void> saveLastPlayedPosition({
    required String playlistId,
    required int songIndex,
    required Duration position,
    Duration? duration,
  }) async {
    final prefs = await this.prefs;
    final key = '$_lastPlayedPositionPrefix$playlistId';
    final data = jsonEncode({
      'playlistId': playlistId,
      'songIndex': songIndex,
      'position': position.inMilliseconds,
      'duration': duration?.inMilliseconds,
      'savedAt': DateTime.now().toIso8601String(),
    });
    await prefs.setString(key, data);
    debugPrint('💾 保存播放位置: 列表=$playlistId, 索引=$songIndex, 进度=${position.inSeconds}s');
  }

  /// 获取指定播放列表的上次播放位置
  Future<Map<String, dynamic>?> getLastPlayedPosition(String playlistId) async {
    final prefs = await this.prefs;
    final key = '$_lastPlayedPositionPrefix$playlistId';
    final data = prefs.getString(key);
    if (data == null) {
      debugPrint('📭 播放列表 $playlistId 没有上次播放位置记录');
      return null;
    }
    
    try {
      final map = jsonDecode(data) as Map<String, dynamic>;
      debugPrint('📖 读取播放位置: 列表=${map['playlistId']}, 索引=${map['songIndex']}');
      return map;
    } catch (e) {
      debugPrint('⚠️ 解析播放位置失败: $e');
      return null;
    }
  }

  /// 清除指定播放列表的上次播放位置
  Future<void> clearLastPlayedPosition(String playlistId) async {
    final prefs = await this.prefs;
    final key = '$_lastPlayedPositionPrefix$playlistId';
    await prefs.remove(key);
    debugPrint('🗑️ 清除播放列表 $playlistId 的播放位置记录');
  }

  /// 获取所有有播放位置记录的播放列表ID（用于调试）
  Future<List<String>> getAllPlaylistsWithPosition() async {
    final prefs = await this.prefs;
    final keys = prefs.getKeys();
    return keys
        .where((key) => key.startsWith(_lastPlayedPositionPrefix))
        .map((key) => key.substring(_lastPlayedPositionPrefix.length))
        .toList();
  }

  Future<void> close() async {
    // SharedPreferences 不需要关闭
  }
}
