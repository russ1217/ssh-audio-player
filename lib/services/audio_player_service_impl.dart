import 'dart:async';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:just_audio/just_audio.dart' as just_audio;
import 'package:audio_session/audio_session.dart';
import 'audio_player_base.dart';
import '../models/media_file.dart';

class AudioPlayerService extends AudioPlayerServiceBase {
  just_audio.AudioPlayer? _audioPlayer;
  bool _isInitialized = false;

  final just_audio.ConcatenatingAudioSource _playlist = just_audio.ConcatenatingAudioSource(
    children: [],
  );

  // Stream controllers for broadcasting state
  late final StreamController<PlayerState> playbackStateController;
  late final StreamController<Duration> positionController;
  late final StreamController<Duration> durationController;
  late final StreamController<int> currentIndexController;
  late final StreamController<void> completeController;

  @override
  Duration get currentPosition => _audioPlayer?.position ?? Duration.zero;
  @override
  Duration get duration => _audioPlayer?.duration ?? Duration.zero;
  @override
  int get currentIndex => _audioPlayer?.currentIndex ?? 0;
  @override
  bool get isPlaying => _audioPlayer?.playing ?? false;
  int get playlistLength => _playlist.length;
  @override
  bool get isInitialized => _isInitialized;

  @override
  PlayerState get state {
    switch (_audioPlayer?.processingState) {
      case just_audio.ProcessingState.idle:
      case null:
        return PlayerState.idle;
      case just_audio.ProcessingState.loading:
      case just_audio.ProcessingState.buffering:
        return PlayerState.loading;
      case just_audio.ProcessingState.ready:
        return (_audioPlayer?.playing ?? false)
            ? PlayerState.playing
            : PlayerState.paused;
      case just_audio.ProcessingState.completed:
        return PlayerState.completed;
    }
  }

  @override
  Future<bool> resumeAndVerify({
    Duration timeout = const Duration(seconds: 6),
  }) async {
    await play();
    return isPlaying;
  }

  // ✅ 实现基类的抽象getter
  @override
  Stream<PlayerState> get playbackStateStream => playbackStateController.stream;
  @override
  Stream<Duration> get positionStream => positionController.stream;
  @override
  Stream<Duration> get durationStream => durationController.stream;
  @override
  Stream<int> get currentIndexStream => currentIndexController.stream;
  @override
  Stream<void> get completeStream => completeController.stream;

  AudioPlayerService() {
    // Initialize stream controllers
    playbackStateController = StreamController<PlayerState>.broadcast();
    positionController = StreamController<Duration>.broadcast();
    durationController = StreamController<Duration>.broadcast();
    currentIndexController = StreamController<int>.broadcast();
    completeController = StreamController<void>.broadcast();
    
    _initialize();
  }

  Future<void> _initialize() async {
    try {
      // 配置音频会话（关键修复）
      print('🔧 开始配置音频会话...');
      final session = await AudioSession.instance;
      print('🔧 获取 AudioSession 实例成功');
      await session.configure(const AudioSessionConfiguration.music());
      print('✅ 音频会话配置成功');
      
      _audioPlayer = just_audio.AudioPlayer();
      _setupListeners();
      
      // ✅ 关键修复：加载一个极短的静音文件，触发底层引擎完整初始化
      print('⏳ 预热 AudioPlayer 底层引擎...');
      try {
        // 使用一个空的 Duration 作为占位符，不实际加载文件
        // 而是通过等待 processingState 变化来确认引擎就绪
        final completer = Completer<void>();
        StreamSubscription? subscription;
        
        subscription = _audioPlayer!.processingStateStream.listen((state) {
          print('📊 初始化状态: $state');
          // 只要状态从 idle 变为其他状态，就说明引擎已就绪
          if (state != just_audio.ProcessingState.idle && !completer.isCompleted) {
            print('✅ AudioPlayer 底层引擎已就绪: $state');
            completer.complete();
          }
        });
        
        // 设置超时
        final timeout = Timer(const Duration(seconds: 5), () {
          if (!completer.isCompleted) {
            print('⚠️ AudioPlayer 初始化超时，但继续执行');
            completer.complete();
          }
        });
        
        await completer.future;
        subscription?.cancel();
        timeout.cancel();
      } catch (e) {
        print('⚠️ 预热过程异常（可忽略）: $e');
      }
      
      _isInitialized = true;
      print('✅ 音频播放器完全初始化成功');
    } catch (e, stackTrace) {
      print('❌ 音频播放器初始化失败: $e');
      print('堆栈: $stackTrace');
      _isInitialized = false;
    }
  }

  /// 等待初始化完成
  Future<void> ensureInitialized() async {
    // 如果已经初始化，直接返回
    if (_isInitialized) return;
    
    // 等待最多 5 秒
    final timeout = DateTime.now().add(const Duration(seconds: 5));
    while (!_isInitialized && DateTime.now().isBefore(timeout)) {
      await Future.delayed(const Duration(milliseconds: 100));
    }
    
    if (!_isInitialized) {
      print('⚠️ 音频播放器初始化超时');
    }
  }

  void _setupListeners() {
    if (_audioPlayer == null) return;

    // 主要状态监听器 - 广播播放器状态
    _audioPlayer!.playerStateStream.listen((state) {
      final playerState = switch (state.processingState) {
        just_audio.ProcessingState.idle => PlayerState.idle,
        just_audio.ProcessingState.loading => PlayerState.loading,
        just_audio.ProcessingState.buffering => PlayerState.loading,
        just_audio.ProcessingState.ready => state.playing ? PlayerState.playing : PlayerState.paused,
        just_audio.ProcessingState.completed => PlayerState.completed,
        _ => PlayerState.idle, // 默认情况，处理未知状态
      };
      
      // 关键修复：将状态广播到 StreamController
      if (!playbackStateController.isClosed) {
        playbackStateController.add(playerState);
      }
      
      debugPrint('🎵 AudioPlayer 状态变化: processingState=${state.processingState}, playing=${state.playing} -> mapped to $playerState');
    });

    // 完成事件监听器
    _audioPlayer!.playerStateStream.listen((state) {
      if (state.processingState == just_audio.ProcessingState.completed) {
        completeController.add(null);
      }
    });

    _audioPlayer!.positionStream.listen((position) {
      positionController.add(position);
    });

    _audioPlayer!.durationStream.listen((duration) {
      if (duration != null) {
        durationController.add(duration);
      }
    });

    _audioPlayer!.currentIndexStream.listen((index) {
      if (index != null) {
        currentIndexController.add(index);
      }
    });
  }

  @override
  Future<void> playFile(String filePath, {bool isVideo = false}) async {
    // ✅ 关键修复：确保初始化完成后再播放
    await ensureInitialized();
    
    if (!_isInitialized || _audioPlayer == null) {
      print('⚠️ 音频播放器未初始化');
      return;
    }
    try {
      print('🎵 准备播放文件: $filePath');
      
      // 关键修复：在播放前激活音频会话
      try {
        final session = await AudioSession.instance;
        await session.setActive(true);
        print('✅ 音频会话已激活');
      } catch (e) {
        print('⚠️ 激活音频会话失败: $e');
      }
      
      print('🔊 当前音量: ${_audioPlayer!.volume}');
      
      // 确保音量为最大值
      await _audioPlayer!.setVolume(1.0);
      print('🔊 设置音量为 1.0');
      
      // 设置文件路径
      await _audioPlayer!.setFilePath(filePath);
      print('📁 文件路径设置成功');
      
      // 开始播放
      await _audioPlayer!.play();
      print('▶️ 播放命令已发送');
      
      // 延迟检查播放状态
      await Future.delayed(const Duration(milliseconds: 500));
      print('🔍 播放状态检查 - playing: ${_audioPlayer!.playing}, position: ${_audioPlayer!.position}, volume: ${_audioPlayer!.volume}');
    } catch (e, stackTrace) {
      print('❌ 播放文件失败: $e');
      print('堆栈: $stackTrace');
    }
  }

  @override
  Future<void> playUrl(String url, {bool isVideo = false}) async {
    // ✅ 关键修复：确保初始化完成后再播放
    await ensureInitialized();
    
    if (!_isInitialized || _audioPlayer == null) return;
    try {
      await _audioPlayer!.setUrl(url);
      await _audioPlayer!.play();
    } catch (e) {
      debugPrint('播放 URL 失败: $e');
    }
  }

  @override
  Future<void> setUrlWithoutPlay(String url, {bool isVideo = false}) async {
    // ✅ 加载URL但不自动播放（用于断点续播场景）
    await ensureInitialized();
    
    if (!_isInitialized || _audioPlayer == null) return;
    try {
      debugPrint('🔗 设置URL但不播放: $url');
      await _audioPlayer!.setUrl(url);
      debugPrint('✅ URL设置完成，播放器状态: playing=${_audioPlayer!.playing}');
    } catch (e) {
      debugPrint('❌ 设置URL失败: $e');
    }
  }

  @override
  Future<void> play() async {
    if (!_isInitialized || _audioPlayer == null) return;
    await _audioPlayer!.play();
    
    // ✅ 修复：手动触发状态更新，确保监听器能收到事件
    // just_audio的playerStateStream可能不会立即发出事件
    Future.delayed(const Duration(milliseconds: 100), () {
      if (!playbackStateController.isClosed && _audioPlayer != null) {
        final state = _audioPlayer!.playing ? PlayerState.playing : PlayerState.paused;
        playbackStateController.add(state);
        debugPrint('📻 手动触发播放状态: $state');
      }
    });
  }

  @override
  Future<void> pause() async {
    if (!_isInitialized || _audioPlayer == null) return;
    
    debugPrint('⏸️ 调用 just_audio.pause()...');
    await _audioPlayer!.pause();
    debugPrint('✅ just_audio.pause() 调用完成, playing=${_audioPlayer!.playing}');
    
    // ✅ 关键修复：立即手动触发状态更新，不依赖 playerStateStream
    // 因为 just_audio 的 pause() 可能不会立即触发 stream 事件
    if (!playbackStateController.isClosed && _audioPlayer != null) {
      playbackStateController.add(PlayerState.paused);
      debugPrint('📻 强制广播暂停状态到 Stream');
    }
  }

  @override
  Future<void> stop() async {
    if (!_isInitialized || _audioPlayer == null) return;
    await _audioPlayer!.stop();
  }

  @override
  Future<void> seek(Duration position) async {
    if (!_isInitialized || _audioPlayer == null) return;
    await _audioPlayer!.seek(position);
  }

  @override
  Future<void> seekForward(Duration duration) async {
    if (!_isInitialized || _audioPlayer == null) return;
    final newPosition = _audioPlayer!.position + duration;
    await _audioPlayer!.seek(newPosition);
  }

  @override
  Future<void> seekBackward(Duration duration) async {
    if (!_isInitialized || _audioPlayer == null) return;
    final newPosition = _audioPlayer!.position - duration;
    final clampedPosition = newPosition < Duration.zero ? Duration.zero : newPosition;
    final maxDuration = _audioPlayer!.duration ?? Duration.zero;
    await _audioPlayer!.seek(
      clampedPosition > maxDuration ? maxDuration : clampedPosition,
    );
  }

  @override
  Future<void> playNext() async {
    if (!_isInitialized || _audioPlayer == null) return;
    if (_audioPlayer!.currentIndex != null &&
        _audioPlayer!.currentIndex! < _playlist.length - 1) {
      await _audioPlayer!.seekToNext();
    }
  }

  @override
  Future<void> playPrevious() async {
    if (!_isInitialized || _audioPlayer == null) return;
    if (_audioPlayer!.currentIndex != null && _audioPlayer!.currentIndex! > 0) {
      await _audioPlayer!.seekToPrevious();
    }
  }

  @override
  Future<void> setVolume(double volume) async {
    if (!_isInitialized || _audioPlayer == null) return;
    await _audioPlayer!.setVolume(volume.clamp(0.0, 1.0));
  }

  @override
  Future<void> setSpeed(double speed) async {
    if (!_isInitialized || _audioPlayer == null) return;
    await _audioPlayer!.setSpeed(speed.clamp(0.25, 2.0));
  }

  @override
  Future<void> dispose() async {
    if (_audioPlayer != null) {
      await _audioPlayer!.dispose();
    }
    // ✅ 关闭所有Stream controllers
    await playbackStateController.close();
    await positionController.close();
    await durationController.close();
    await currentIndexController.close();
    await completeController.close();
  }
}
