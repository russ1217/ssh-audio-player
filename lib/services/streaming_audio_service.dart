import 'dart:async';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:dartssh2/dartssh2.dart';

/// 本地 HTTP 流式音频服务
/// 将 SFTP 远程文件通过 HTTP 流式传输给 just_audio
class StreamingAudioService {
  HttpServer? _server;
  StreamSubscription<HttpRequest>? _serverSub;
  SSHClient? _streamingSshClient; // 独立的 SSH 连接用于流式传输
  int? _port;

  /// ✅ SSH 断开只通知一次，避免多个 HTTP 请求重复触发重连
  bool _disconnectNotified = false;
  
  // SSH 断开回调
  Function()? onSshDisconnected;

  /// 流式服务是否仍在运行（HTTP 服务 + 流式 SSH 连接都可用）
  bool get isRunning => _server != null && _streamingSshClient != null;

  /// 当前流式播放地址
  String? get streamUrl => _port == null ? null : 'http://127.0.0.1:$_port/stream';

  /// 启动流式服务并返回播放 URL
  /// [sshClient] 旧版兼容参数（实际数据传输使用内部的独立连接）
  /// [remotePath] 远程文件路径
  /// [fileSize] 文件大小（可选，会自动获取）
  /// [sshConfig] SSH 配置（用于创建独立的流式连接）
  Future<String> startStreaming({
    SSHClient? sshClient,
    required String remotePath,
    required Future<SSHClient> Function() createNewSshClient, // 工厂函数：创建新的 SSH 连接
    int? fileSize,
  }) async {
    // 停止之前的服务
    await stop();

    // 创建独立的 SSH 连接用于流式传输
    _streamingSshClient = await createNewSshClient();
    debugPrint('🔗 流式服务独立 SSH 连接已建立');

    // 在随机端口启动 HTTP 服务器
    _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _port = _server!.port;
    debugPrint('🌐 HTTP 流式服务启动在端口 $_port');

    final streamingClient = _streamingSshClient!;

    // 处理请求
    // ✅ 保存订阅并捕获异常：旧实现无 onError，服务器错误会成为未处理异常
    _serverSub = _server!.listen((request) async {
      try {
        await _handleHttpRequest(request, streamingClient, remotePath, fileSize);
      } catch (e, stackTrace) {
        debugPrint('❌ 处理流式请求失败: $e');
        debugPrint('📚 $stackTrace');
        try {
          await request.response.close();
        } catch (_) {}
      }
    }, onError: (Object e) {
      debugPrint('❌ HTTP 流式服务异常: $e');
    });

    final url = 'http://127.0.0.1:$_port/stream';
    debugPrint('🔗 流式播放 URL: $url');
    return url;
  }

  /// 停止流式服务
  Future<void> stop() async {
    // ✅ 先取消订阅，避免 close 过程中再回调已作废的请求
    try {
      await _serverSub?.cancel();
    } catch (_) {}
    _serverSub = null;

    if (_server != null) {
      try {
        await _server!.close(force: true);
        _server = null;
        debugPrint('🛑 HTTP 流式服务已停止');
      } catch (e) {
        debugPrint('⚠️ 停止 HTTP 服务异常（可忽略）: $e');
      }
    }
    if (_streamingSshClient != null) {
      try {
        _streamingSshClient!.close();
        _streamingSshClient = null;
        debugPrint('🛑 流式 SSH 连接已关闭');
      } catch (e) {
        // SSH 已断开时关闭会抛出异常，忽略
        debugPrint('⚠️ 关闭流式 SSH 连接异常（SSH已断开）: $e');
        _streamingSshClient = null;
      }
    }
    _disconnectNotified = false;
    // ✅ 关键修复：端口也要清空，否则 stop() 后 streamUrl 仍返回旧地址
    _port = null;
  }

  Future<void> _handleHttpRequest(
    HttpRequest request,
    SSHClient sshClient,
    String remotePath,
    int? fileSize,
  ) async {
    // 检查 SSH 连接是否还有效
    try {
      await sshClient.run('echo test').timeout(const Duration(seconds: 5));
    } catch (e) {
      debugPrint('⚠️ 流式 SSH 连接已断开，拒绝新的流式请求');
      
      // 通知 AppProvider SSH 已断开，触发重连
      if (!_disconnectNotified && onSshDisconnected != null) {
        _disconnectNotified = true; // 防止重复触发
        onSshDisconnected!();
      }
      
      request.response.statusCode = HttpStatus.serviceUnavailable;
      request.response.headers.set(HttpHeaders.contentTypeHeader, 'text/plain');
      request.response.write('SSH connection lost');
      await request.response.close();
      return;
    }

    // 重置标志，允许下次检测
    _disconnectNotified = false;

    // 解析 Range 请求头（支持 seek）
    int startByte = 0;
    int? endByte;
    final rangeHeader = request.headers.value(HttpHeaders.rangeHeader);

    if (rangeHeader != null) {
      final match = RegExp(r'bytes=(\d+)(?:-(\d*))?').firstMatch(rangeHeader);
      if (match != null) {
        startByte = int.parse(match.group(1)!);
        final endStr = match.group(2);
        if (endStr != null && endStr.isNotEmpty) {
          endByte = int.parse(endStr);
        }
      }
    }

    debugPrint('📡 HTTP 请求: Range: bytes=$startByte-${endByte ?? ""}');

    // 获取文件大小（失败时直接返回 500，避免异常穿透出请求处理）
    int totalSize;
    try {
      totalSize = fileSize ?? await _getFileSize(sshClient, remotePath);
    } catch (e) {
      debugPrint('❌ 获取远端文件大小失败: $e');
      request.response.statusCode = HttpStatus.internalServerError;
      request.response.write('Failed to stat remote file');
      await request.response.close();
      return;
    }

    if (totalSize <= 0) {
      debugPrint('⚠️ 无法获取文件大小（$remotePath），拒绝流式请求');
      request.response.statusCode = HttpStatus.internalServerError;
      request.response.write('Unknown file size');
      await request.response.close();
      return;
    }

    endByte ??= totalSize - 1;

    final contentLength = endByte - startByte + 1;

    // 设置响应头（支持 Range 请求）
    if (rangeHeader != null) {
      request.response.statusCode = HttpStatus.partialContent;
      request.response.headers.set(
        HttpHeaders.contentRangeHeader,
        'bytes $startByte-$endByte/$totalSize',
      );
      request.response.headers.set(
        HttpHeaders.acceptRangesHeader,
        'bytes',
      );
    } else {
      request.response.headers.set(
        HttpHeaders.acceptRangesHeader,
        'bytes',
      );
    }

    request.response.headers.set(
      HttpHeaders.contentTypeHeader,
      _getContentType(remotePath),
    );
    request.response.headers.set(
      HttpHeaders.contentLengthHeader,
      contentLength.toString(),
    );

    // 从 SFTP 读取并流式传输
    SftpClient? sftp;
    SftpFile? file;
    try {
      sftp = await sshClient.sftp();
      file = await sftp.open(remotePath);

      const bufferSize = 64 * 1024; // 64KB
      int position = startByte;
      int remaining = contentLength;

      while (remaining > 0) {
        final toRead = remaining < bufferSize ? remaining : bufferSize;
        final chunk = await file.readBytes(length: toRead, offset: position);

        if (chunk.isEmpty) break;

        request.response.add(chunk);
        await request.response.flush();

        position += chunk.length;
        remaining -= chunk.length;
      }
    } catch (e) {
      debugPrint('❌ SFTP 流式传输失败: $e');
      // ✅ 已开始写响应时无法再改状态码，包一层 try 避免二次抛错
      try {
        request.response.statusCode = HttpStatus.internalServerError;
      } catch (_) {}
    } finally {
      try {
        await file?.close();
        sftp?.close();
      } catch (_) {}
    }

    await request.response.close();
  }

  Future<int> _getFileSize(SSHClient sshClient, String remotePath) async {
    SftpClient? sftp;
    try {
      sftp = await sshClient.sftp();
      final attrs = await sftp.stat(remotePath);
      return attrs.size ?? 0;
    } finally {
      try {
        sftp?.close();
      } catch (_) {}
    }
  }

  String _getContentType(String path) {
    final ext = path.split('.').last.toLowerCase();
    switch (ext) {
      case 'mp3':
        return 'audio/mpeg';
      case 'mp4':
      case 'm4a':
        return 'audio/mp4';
      case 'flac':
        return 'audio/flac';
      case 'ogg':
        return 'audio/ogg';
      case 'wav':
        return 'audio/wav';
      case 'aac':
        return 'audio/aac';
      case 'wma':
        return 'audio/x-ms-wma';
      default:
        return 'audio/mpeg';
    }
  }
}
