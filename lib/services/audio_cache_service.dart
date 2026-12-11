import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import 'ssh_service.dart';

/// 缓存任务被取消或带宽不足时抛出，用于中断进行中的整曲缓存
class _CacheAborted implements Exception {
  const _CacheAborted(this.reason);

  final String reason;

  @override
  String toString() => reason;
}

/// 缓存文件条目（用于超限清理）
class _CacheEntry {
  _CacheEntry(this.file, this.size, this.modified);

  final File file;
  final int size;
  final DateTime modified;
}

/// 远程音频本地缓存
///
/// 把 SSH 远端文件整份落盘缓存，播放时优先使用本地副本。
/// 目的：网络短暂中断时，当前曲目与下一条曲目仍可继续播放。
///
/// 设计要点：
/// - 缓存目录位于应用缓存目录下，系统空间不足时可被回收；
/// - 文件名为「远程路径哈希 + 扩展名」，避免中文/特殊字符与同名冲突；
/// - 下载任务串行执行，避免并发抢占带宽；
/// - 采样下载速率，连续偏低时判定带宽不足并中止本次缓存。
class AudioCacheService {
  AudioCacheService(this._sshService);

  final SSHService _sshService;

  static const String _dirName = 'audio_cache';

  /// 低于该速率（字节/秒）视为带宽不足，主动放弃预缓存
  static const int minSpeedBytesPerSecond = 200 * 1024;

  /// 缓存总量上限，超出后按修改时间从旧到新清理
  static const int maxCacheBytes = 2 * 1024 * 1024 * 1024;

  /// 连续多次低速采样才中止，避免瞬时抖动误判
  static const int _lowSpeedSamplesBeforeAbort = 3;

  /// 速率采样窗口
  static const int _speedSampleWindowMs = 2000;

  /// 长时间无下载进度（如网络静默断开、SFTP 读卡死）判定为失效
  static const int _inactivityTimeoutMs = 45000;

  Directory? _cacheDir;
  bool _initialized = false;

  /// 每次取消都会自增，进行中的下载据此自行退出
  int _generation = 0;

  /// 串行队列，保证同一时间只有一个下载任务
  Future<void> _queue = Future<void>.value();

  final Set<String> _inFlight = <String>{};

  int _fileCount = 0;

  bool get isInitialized => _initialized;

  int get fileCount => _fileCount;

  Future<void> init() async {
    if (_initialized) return;
    try {
      final base = await getApplicationCacheDirectory();
      final dir = Directory('${base.path}/$_dirName');
      if (!await dir.exists()) {
        await dir.create(recursive: true);
      }
      _cacheDir = dir;
      _initialized = true;
      // ✅ 清理上次异常退出（进程被杀/看门狗中止）遗留的 .part 半成品
      await _cleanupPartFiles(dir);
      _fileCount = await _scanFileCount();
      debugPrint('💾 音频缓存目录就绪: ${dir.path} ($_fileCount 个文件)');
    } catch (e) {
      debugPrint('⚠️ 初始化音频缓存失败: $e');
    }
  }

  /// 稳定的缓存键：对远程路径做双 FNV-1a 哈希，得到 64 位十六进制串
  String cacheKey(String remotePath) {
    var h1 = 0x811c9dc5;
    var h2 = 0x01000193;
    for (final byte in utf8.encode(remotePath)) {
      h1 = ((h1 ^ byte) * 0x01000193) & 0xFFFFFFFF;
      h2 = ((h2 ^ byte) * 0x85ebca6b) & 0xFFFFFFFF;
    }
    return '${h1.toRadixString(16).padLeft(8, '0')}'
        '${h2.toRadixString(16).padLeft(8, '0')}';
  }

  String _extensionOf(String remotePath) {
    final name = remotePath.split('/').last;
    final dot = name.lastIndexOf('.');
    if (dot <= 0 || dot == name.length - 1) return 'bin';
    final ext = name.substring(dot + 1).toLowerCase();
    return RegExp(r'^[a-z0-9]{1,5}$').hasMatch(ext) ? ext : 'bin';
  }

  File? _fileFor(String remotePath) {
    final dir = _cacheDir;
    if (dir == null) return null;
    return File(
      '${dir.path}/${cacheKey(remotePath)}.${_extensionOf(remotePath)}',
    );
  }

  Future<void> _cleanupPartFiles(Directory dir) async {
    try {
      var removed = 0;
      await for (final entity in dir.list()) {
        if (entity is File && entity.path.endsWith('.part')) {
          try {
            await entity.delete();
            removed++;
          } catch (_) {}
        }
      }
      if (removed > 0) {
        debugPrint('🧹 清理未完成的缓存文件: $removed 个');
      }
    } catch (e) {
      debugPrint('⚠️ 清理未完成缓存失败: $e');
    }
  }

  /// 返回可用的本地缓存路径，未缓存或文件异常时返回 null
  Future<String?> getCachedPath(String remotePath) async {
    if (!_initialized) await init();
    final file = _fileFor(remotePath);
    if (file == null) return null;
    try {
      if (await file.exists() && await file.length() > 0) {
        return file.path;
      }
    } catch (e) {
      debugPrint('⚠️ 检查缓存失败: $e');
    }
    return null;
  }

  Future<bool> hasCache(String remotePath) async =>
      (await getCachedPath(remotePath)) != null;

  /// 排队缓存指定远程文件，返回是否已完整落盘
  ///
  /// [force] 为 true 时忽略已有缓存重新下载。
  Future<bool> scheduleCache(String remotePath, {bool force = false}) {
    final key = cacheKey(remotePath);
    if (_inFlight.contains(key)) {
      debugPrint('⏳ 已在缓存队列中，跳过: ${_fileName(remotePath)}');
      return Future<bool>.value(false);
    }
    _inFlight.add(key);
    final generation = _generation;

    final task = _queue.then((_) async {
      try {
        if (generation != _generation) return false;
        if (!force && await hasCache(remotePath)) {
          debugPrint('✅ 已存在缓存: ${_fileName(remotePath)}');
          return true;
        }

        final target = _fileFor(remotePath);
        if (target == null) return false;
        final part = File('${target.path}.part');
        if (await part.exists()) {
          try {
            await part.delete();
          } catch (_) {}
        }

        final size = await _download(remotePath, part.path, generation);
        if (size <= 0) {
          throw const _CacheAborted('下载内容为空');
        }

        if (await target.exists()) {
          try {
            await target.delete();
          } catch (_) {}
        }
        await part.rename(target.path);

        _fileCount = await _scanFileCount();
        debugPrint('💾 缓存完成: ${_fileName(remotePath)} (${_formatSize(size)})');
        await _enforceLimit(keepPath: target.path);
        return true;
      } on _CacheAborted catch (e) {
        debugPrint('⚠️ 缓存中止: ${_fileName(remotePath)} - $e');
        await _deletePart(remotePath);
        return false;
      } catch (e) {
        debugPrint('❌ 缓存失败: ${_fileName(remotePath)} - $e');
        await _deletePart(remotePath);
        return false;
      } finally {
        _inFlight.remove(key);
      }
    });

    _queue = task.then<void>((_) {}, onError: (_) {});
    return task;
  }

  Future<int> _download(
    String remotePath,
    String localPath,
    int generation,
  ) async {
    if (_sshService.getClient() == null) {
      throw const _CacheAborted('SSH 未连接');
    }

    var sampledBytes = 0;
    var lastSampleMs = DateTime.now().millisecondsSinceEpoch;
    var lastProgressMs = lastSampleMs;
    var lowSpeedSamples = 0;
    // ✅ 看门狗超时后置位：SFTP 读取无法从外部取消，
    // 让进度回调在下一个分块处主动抛错以中断底层下载
    var aborted = false;

    final download = _sshService.downloadFileStreaming(
      remotePath: remotePath,
      localPath: localPath,
      progressCallback: (downloaded, total) {
        if (aborted) {
          throw const _CacheAborted('下载超时');
        }
        lastProgressMs = DateTime.now().millisecondsSinceEpoch;
        if (generation != _generation) {
          throw const _CacheAborted('任务已取消');
        }

        final elapsed = lastProgressMs - lastSampleMs;
        if (elapsed < _speedSampleWindowMs) return;

        final delta = downloaded - sampledBytes;
        final bytesPerSecond = delta * 1000 / elapsed;
        sampledBytes = downloaded;
        lastSampleMs = lastProgressMs;

        if (bytesPerSecond < minSpeedBytesPerSecond) {
          lowSpeedSamples++;
          debugPrint('🐢 缓存速率偏低: ${_formatSize(bytesPerSecond.round())}/s '
              '($lowSpeedSamples/$_lowSpeedSamplesBeforeAbort)');
          if (lowSpeedSamples >= _lowSpeedSamplesBeforeAbort) {
            throw const _CacheAborted('网络带宽不足');
          }
        } else {
          lowSpeedSamples = 0;
        }
      },
    );

    // 看门狗：TCP 静默断开时 SFTP 读可能长期不返回，
    // 无进度超时就放弃本次缓存，避免串行队列被永久卡住
    while (true) {
      final finished = await Future.any<bool>([
        download.then((_) => true, onError: (_) => true),
        Future<bool>.delayed(const Duration(seconds: 10), () => false),
      ]);
      if (finished) break;
      if (DateTime.now().millisecondsSinceEpoch - lastProgressMs >
          _inactivityTimeoutMs) {
        aborted = true;
        throw const _CacheAborted('下载长时间无响应');
      }
    }

    // 让真实异常（取消/网络错误）向上传播
    await download;
    return File(localPath).length();
  }

  /// 取消所有排队与进行中的缓存任务（切歌、停止播放、清缓存时调用）
  void cancelAll() {
    _generation++;
    _inFlight.clear();
    debugPrint('🚫 已取消所有音频缓存任务');
  }

  Future<int> getTotalSize() async {
    final dir = _cacheDir;
    if (dir == null) return 0;
    var total = 0;
    try {
      await for (final entity in dir.list()) {
        if (entity is File) {
          try {
            total += await entity.length();
          } catch (_) {}
        }
      }
    } catch (e) {
      debugPrint('⚠️ 统计缓存大小失败: $e');
    }
    return total;
  }

  Future<void> clear() async {
    cancelAll();
    final dir = _cacheDir;
    if (dir == null) return;

    var removed = 0;
    try {
      await for (final entity in dir.list()) {
        if (entity is File) {
          try {
            await entity.delete();
            removed++;
          } catch (_) {}
        }
      }
    } catch (e) {
      debugPrint('⚠️ 清除音频缓存失败: $e');
    }
    _fileCount = 0;
    debugPrint('🗑️ 已清除音频缓存: $removed 个文件');
  }

  Future<int> _scanFileCount() async {
    final dir = _cacheDir;
    if (dir == null) return 0;
    var count = 0;
    try {
      await for (final entity in dir.list()) {
        if (entity is File && !entity.path.endsWith('.part')) {
          count++;
        }
      }
    } catch (_) {}
    return count;
  }

  Future<void> _deletePart(String remotePath) async {
    final target = _fileFor(remotePath);
    if (target == null) return;
    final part = File('${target.path}.part');
    try {
      if (await part.exists()) await part.delete();
    } catch (_) {}
  }

  /// 缓存总量超限时删除最旧的文件，[keepPath] 保留不动
  Future<void> _enforceLimit({String? keepPath}) async {
    final dir = _cacheDir;
    if (dir == null) return;
    try {
      final entries = <_CacheEntry>[];
      var total = 0;
      await for (final entity in dir.list()) {
        if (entity is! File || entity.path.endsWith('.part')) continue;
        try {
          final stat = await entity.stat();
          entries.add(_CacheEntry(entity, stat.size, stat.modified));
          total += stat.size;
        } catch (_) {}
      }
      if (total <= maxCacheBytes) return;

      entries.sort((a, b) => a.modified.compareTo(b.modified));
      for (final entry in entries) {
        if (total <= maxCacheBytes) break;
        if (keepPath != null && entry.file.path == keepPath) continue;
        try {
          await entry.file.delete();
          total -= entry.size;
          debugPrint('🧹 缓存超限，清理旧文件: ${entry.file.path}');
        } catch (_) {}
      }
      _fileCount = await _scanFileCount();
    } catch (e) {
      debugPrint('⚠️ 缓存超限清理失败: $e');
    }
  }

  String _fileName(String remotePath) => remotePath.split('/').last;

  static String _formatSize(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) {
      return '${(bytes / 1024).toStringAsFixed(1)} KB';
    }
    if (bytes < 1024 * 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
  }
}
