import 'dart:async';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:just_audio/just_audio.dart' hide PlayerState;
import 'package:audio_session/audio_session.dart';
import 'audio_player_base.dart';

// 根据平台创建不同的音频播放器实现
AudioPlayerServiceBase createAudioPlayerService() {
  if (Platform.isLinux || Platform.isMacOS || Platform.isWindows) {
    debugPrint('🖥️ 检测到桌面平台，使用音频播放器空实现');
    return _DesktopAudioPlayerService();
  } else {
    debugPrint('📱 检测到移动平台，使用音频播放器完整实现');
    return _MobileAudioPlayerService();
  }
}

// 桌面平台空实现
class _DesktopAudioPlayerService extends AudioPlayerServiceBase {
  bool _isInitialized = false;

  @override
  bool get isInitialized => _isInitialized;
  
  @override
  bool get isPlaying => false;
  
  @override
  Duration get currentPosition => Duration.zero;
  
  @override
  Duration get duration => Duration.zero;
  
  @override
  int get currentIndex => 0;

  @override
  PlayerState get state => PlayerState.idle;

  @override
  Future<bool> resumeAndVerify({
    Duration timeout = const Duration(seconds: 6),
  }) async {
    return false;
  }

  // ✅ 实现基类的抽象Stream getter（桌面平台返回空流）
  @override
  Stream<PlayerState> get playbackStateStream => const Stream.empty();
  @override
  Stream<Duration> get positionStream => const Stream.empty();
  @override
  Stream<Duration> get durationStream => const Stream.empty();
  @override
  Stream<int> get currentIndexStream => const Stream.empty();
  @override
  Stream<void> get completeStream => const Stream.empty();

  _DesktopAudioPlayerService() {
    debugPrint('⚠️ 桌面平台不支持音频播放（仅用于开发和测试 UI）');
    _isInitialized = false;
  }

  @override
  Future<void> ensureInitialized() async {
    // 桌面平台不需要初始化，直接返回
    _isInitialized = true;
  }

  @override
  Future<void> playFile(String filePath, {bool isVideo = false}) async {
    debugPrint('⚠️ 桌面平台不支持播放文件: $filePath');
  }

  @override
  Future<void> playUrl(String url, {bool isVideo = false}) async {
    debugPrint('⚠️ 桌面平台不支持播放 URL: $url');
  }

  @override
  Future<void> setUrlWithoutPlay(String url, {bool isVideo = false}) async {
    debugPrint('⚠️ 桌面平台不支持加载 URL（不播放）: $url');
  }

  @override
  Future<void> play() async {
    debugPrint('⚠️ 桌面平台不支持播放');
  }

  @override
  Future<void> pause() async {
    debugPrint('⚠️ 桌面平台不支持暂停');
  }

  @override
  Future<void> stop() async {
    debugPrint('⚠️ 桌面平台不支持停止');
  }

  @override
  Future<void> seek(Duration position) async {
    debugPrint('⚠️ 桌面平台不支持 seek');
  }

  @override
  Future<void> seekForward(Duration duration) async {
    debugPrint('⚠️ 桌面平台不支持快进');
  }

  @override
  Future<void> seekBackward(Duration duration) async {
    debugPrint('⚠️ 桌面平台不支持快退');
  }

  @override
  Future<void> playNext() async {
    debugPrint('⚠️ 桌面平台不支持下一曲');
  }

  @override
  Future<void> playPrevious() async {
    debugPrint('⚠️ 桌面平台不支持上一曲');
  }

  @override
  Future<void> setVolume(double volume) async {
    debugPrint('⚠️ 桌面平台不支持设置音量');
  }

  @override
  Future<void> setSpeed(double speed) async {
    debugPrint('⚠️ 桌面平台不支持设置播放速度');
  }

  @override
  Future<void> dispose() async {
    // 桌面平台不需要关闭任何资源
  }
}

// 移动平台完整实现
class _MobileAudioPlayerService extends AudioPlayerServiceBase {
  AudioPlayer? _audioPlayer;
  bool _isInitialized = false;

  /// ✅ 完成事件去重：completed 状态可能被多次上报，重复 add 会导致上层连续跳歌
  bool _completionDispatched = false;

  final ConcatenatingAudioSource _playlist = ConcatenatingAudioSource(
    children: [],
  );

  // ✅ 音频会话与打断监听
  AudioSession? _audioSession;
  StreamSubscription<AudioInterruptionEvent>? _interruptionSubscription;
  StreamSubscription<void>? _noisySubscription;

  /// 本次暂停是否由系统打断（来电等）引起，用于中断结束后自动续播
  bool _interruptedBySystem = false;

  /// 用于作废过期的“中断结束自动续播”请求
  int _interruptionToken = 0;

  /// 中断结束后延迟多少毫秒再请求续播（给系统释放音频焦点留时间）
  static const Duration _interruptionResumeDelay =
      Duration(milliseconds: 800);

  // ✅ 最近一次广播的播放器状态
  PlayerState _state = PlayerState.idle;

  // 流控制器
  final _playbackStateController = StreamController<PlayerState>.broadcast();
  final _positionController = StreamController<Duration>.broadcast();
  final _durationController = StreamController<Duration>.broadcast();
  final _currentIndexController = StreamController<int>.broadcast();
  final _completeController = StreamController<void>.broadcast();

  @override
  Stream<PlayerState> get playbackStateStream => _playbackStateController.stream;
  @override
  Stream<Duration> get positionStream => _positionController.stream;
  @override
  Stream<Duration> get durationStream => _durationController.stream;
  @override
  Stream<int> get currentIndexStream => _currentIndexController.stream;
  @override
  Stream<void> get completeStream => _completeController.stream;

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
  PlayerState get state => _state;

  _MobileAudioPlayerService() {
    _initialize();
  }

  @override
  Future<void> ensureInitialized() async {
    // 如果已经初始化，直接返回
    if (_isInitialized) return;
    
    // 等待最多 5 秒
    final timeout = DateTime.now().add(const Duration(seconds: 5));
    while (!_isInitialized && DateTime.now().isBefore(timeout)) {
      await Future.delayed(const Duration(milliseconds: 100));
    }
    
    if (!_isInitialized) {
      debugPrint('⚠️ 移动端音频播放器初始化超时');
    }
  }

  @override
  Future<void> dispose() async {
    await _interruptionSubscription?.cancel();
    await _noisySubscription?.cancel();
    _interruptionSubscription = null;
    _noisySubscription = null;

    try {
      await _audioSession?.setActive(false);
    } catch (e) {
      debugPrint('⚠️ 释放音频会话失败（可忽略）: $e');
    }

    if (_audioPlayer != null) {
      await _audioPlayer!.dispose();
    }
    _playbackStateController.close();
    _positionController.close();
    _durationController.close();
    _currentIndexController.close();
    _completeController.close();
  }

  Future<void> _initialize() async {
    try {
      // ✅ 关键修复：必须先把音频会话配置成 music，否则来电、其他应用播报等
      // 抢占音频焦点后，再次激活音频会话可能失败，表现就是"按播放键没反应"
      await _configureAudioSession();

      _audioPlayer = AudioPlayer();
      _setupListeners();
      _isInitialized = true;
      debugPrint('✅ 移动端音频播放器初始化成功');
    } catch (e, stackTrace) {
      debugPrint('❌ 移动端音频播放器初始化失败: $e');
      debugPrint('堆栈: $stackTrace');
      _isInitialized = false;
    }
  }

  /// 配置音频会话，并监听来电、其他应用抢占焦点、拔出耳机等系统打断事件
  Future<void> _configureAudioSession() async {
    try {
      _audioSession = await AudioSession.instance;
      await _audioSession!.configure(const AudioSessionConfiguration.music());
      debugPrint('✅ 音频会话已配置为 music');

      // 来电 / 其他应用播放 → 系统会通过中断事件通知，这里主动暂停
      _interruptionSubscription = _audioSession!.interruptionEventStream.listen(
        (event) {
          debugPrint('🎧 音频中断事件: begin=${event.begin}, type=${event.type}');
          if (event.begin) {
            // 系统打断：暂停并标记，待中断结束后自动续播
            _interruptedBySystem = _pauseByInterruption();
            if (_interruptedBySystem) {
              onInterruptionBegan?.call();
            }
          } else if (_interruptedBySystem) {
            _interruptedBySystem = false;
            _scheduleInterruptionResume();
          }
        },
        onError: (Object e) {
          debugPrint('⚠️ 音频中断监听异常: $e');
        },
      );

      // 拔出耳机 / 蓝牙断连：只暂停，不自动续播（属于用户意图）
      _noisySubscription = _audioSession!.becomingNoisyEventStream.listen(
        (_) {
          debugPrint('🎧 音频输出设备已断开（becoming noisy），暂停播放');
          _pauseByInterruption(countAsInterruption: false);
        },
        onError: (Object e) {
          debugPrint('⚠️ becomingNoisy 监听异常: $e');
        },
      );
    } catch (e) {
      debugPrint('⚠️ 配置音频会话失败（可忽略）: $e');
    }
  }

  /// 系统打断时立即暂停，并广播状态
  ///
  /// 返回本次暂停是否应计作“系统打断”（用于中断结束后自动续播）；
  /// 播放器本来就没在播放时返回 false。
  bool _pauseByInterruption({bool countAsInterruption = true}) {
    final player = _audioPlayer;
    if (!_isInitialized || player == null) return false;
    if (!player.playing) {
      debugPrint('ℹ️ 播放器当前并未在播放，忽略打断暂停');
      return false;
    }

    // 打断回调中不能阻塞，直接发送暂停请求
    player.pause().catchError((Object e) {
      debugPrint('⚠️ 打断暂停失败: $e');
    });
    _broadcastState(PlayerState.paused);
    return countAsInterruption;
  }

  /// 中断结束后延迟回调上层，请求自动续播
  ///
  /// 延迟期间若用户自己操作了播放/暂停，或已重新开始播放，则放弃本次续播。
  void _scheduleInterruptionResume() {
    final token = ++_interruptionToken;
    debugPrint('🎧 音频中断结束，${_interruptionResumeDelay.inMilliseconds}ms 后请求自动续播');
    Future<void>.delayed(_interruptionResumeDelay, () {
      if (token != _interruptionToken) {
        debugPrint('ℹ️ 自动续播请求已过期，忽略');
        return;
      }
      final player = _audioPlayer;
      if (player == null || !_isInitialized) return;
      if (player.playing) {
        debugPrint('ℹ️ 中断结束后已在播放，跳过自动续播');
        return;
      }
      debugPrint('🎧 通知上层自动续播');
      onInterruptionEnded?.call();
    });
  }

  /// 作废尚未执行的自动续播（切换数据源、停止播放、用户操作时调用）
  void _cancelInterruptionResume() {
    _interruptionToken++;
    _interruptedBySystem = false;
  }

  /// 广播播放器状态（内部统一入口，便于同步 _state）
  void _broadcastState(PlayerState newState) {
    _state = newState;
    if (!_playbackStateController.isClosed) {
      _playbackStateController.add(newState);
    }
  }

  /// 激活音频会话（带重试）
  ///
  /// 来电刚结束时系统可能还没把音频焦点还回来，此时激活会失败；
  /// 必须重试几次，否则 just_audio 会直接放弃本次播放请求（静默无声）。
  Future<bool> _ensureAudioSessionActive({int retries = 3}) async {
    for (var attempt = 0; attempt <= retries; attempt++) {
      try {
        final session = _audioSession ?? await AudioSession.instance;
        _audioSession = session;
        if (await session.setActive(true)) {
          return true;
        }
        debugPrint('⚠️ 激活音频会话失败（第 ${attempt + 1} 次）');
      } catch (e) {
        debugPrint('⚠️ 激活音频会话异常（第 ${attempt + 1} 次）: $e');
      }

      if (attempt < retries) {
        await Future.delayed(const Duration(milliseconds: 400));
      }
    }
    debugPrint('❌ 音频会话激活失败，本次播放可能无声');
    return false;
  }

  void _setupListeners() {
    if (_audioPlayer == null) return;

    // ✅ 监听播放器状态变化并广播到 Stream
    _audioPlayer!.playerStateStream.listen((state) {
      debugPrint('📊 just_audio 状态变化: processingState=${state.processingState}, playing=${state.playing}');

      PlayerState mappedState;
      switch (state.processingState) {
        case ProcessingState.idle:
          mappedState = PlayerState.idle;
          break;
        case ProcessingState.loading:
        case ProcessingState.buffering:
          mappedState = PlayerState.loading;
          break;
        case ProcessingState.ready:
          mappedState = state.playing ? PlayerState.playing : PlayerState.paused;
          break;
        case ProcessingState.completed:
          // ✅ 去重：只要还没派发过完成事件才 add
          if (!_completionDispatched) {
            _completionDispatched = true;
            _completeController.add(null); // 保留原有的完成事件
          }
          mappedState = PlayerState.completed;
          break;
      }

      // ✅ 离开 completed 状态后重置去重标记，便于下一曲正常触发
      if (state.processingState != ProcessingState.completed) {
        _completionDispatched = false;
      }

      _broadcastState(mappedState);
      debugPrint('📻 广播播放器状态: $mappedState');
    }, onError: (Object e, StackTrace stackTrace) {
      // 流式播放时底层数据源断开（HTTP 流失效、SSH 断网等）会走到这里，
      // 必须把状态同步出去，否则界面会停在"播放中"，用户点播放键就变成暂停
      debugPrint('❌ 播放器状态流异常: $e');
      _broadcastState(PlayerState.paused);
    });

    _audioPlayer!.positionStream.listen((position) {
      if (!_positionController.isClosed) {
        _positionController.add(position);
      }
    });

    _audioPlayer!.durationStream.listen((duration) {
      if (duration != null && !_durationController.isClosed) {
        _durationController.add(duration);
      }
    });

    _audioPlayer!.currentIndexStream.listen((index) {
      if (index != null && !_currentIndexController.isClosed) {
        _currentIndexController.add(index);
      }
    });
  }

  @override
  Future<void> playFile(String filePath, {bool isVideo = false}) async {
    if (!_isInitialized || _audioPlayer == null) return;
    _cancelInterruptionResume();
    
    try {
      debugPrint('🎵 准备播放文件: $filePath');
      
      // ✅ 关键修复：在播放前激活音频会话（解决冷启动/打断后无声问题）
      await _ensureAudioSessionActive();
      
      // 检查文件是否存在
      final file = File(filePath);
      if (!await file.exists()) {
        debugPrint('❌ 文件不存在: $filePath');
        return;
      }
      final fileSize = await file.length();
      debugPrint('📁 文件大小: ${fileSize ~/ 1024} KB');
      
      // ✅ 关键修复：确保音量为最大值
      debugPrint('🔊 当前音量: ${_audioPlayer!.volume}');
      await _audioPlayer!.setVolume(1.0);
      debugPrint('🔊 设置音量为 1.0');
      
      debugPrint('🎵 正在加载文件到播放器...');
      await _audioPlayer!.setFilePath(filePath);
      debugPrint('🎵 文件加载成功，持续时间: ${_audioPlayer!.duration}');
      
      debugPrint('🎵 正在启动播放...');
      await play();
      debugPrint('🎵 播放命令已发送');
      
      // ✅ 关键修复：延迟检查播放状态，便于调试
      await Future.delayed(const Duration(milliseconds: 500));
      debugPrint('🔍 播放状态检查 - playing: ${_audioPlayer!.playing}, position: ${_audioPlayer!.position}, volume: ${_audioPlayer!.volume}');
    } catch (e, stackTrace) {
      debugPrint('❌ 播放文件失败: $e');
      debugPrint('堆栈: $stackTrace');
      rethrow;
    }
  }

  @override
  Future<void> playUrl(String url, {bool isVideo = false}) async {
    if (!_isInitialized || _audioPlayer == null) return;
    _cancelInterruptionResume();
    try {
      debugPrint('🎵 准备播放 URL: $url');
      
      // ✅ 关键修复：在播放前激活音频会话
      try {
        final session = await AudioSession.instance;
        await session.setActive(true);
        debugPrint('✅ 音频会话已激活');
      } catch (e) {
        debugPrint('⚠️ 激活音频会话失败: $e');
      }
      
      // ✅ 关键修复：确保音量为最大值
      await _audioPlayer!.setVolume(1.0);
      debugPrint('🔊 设置音量为 1.0');
      
      await _audioPlayer!.setUrl(url);
      debugPrint('🎵 URL 加载成功，持续时间: ${_audioPlayer!.duration}');
      await play();
      debugPrint('🎵 播放命令已发送');
    } catch (e, stackTrace) {
      debugPrint('❌ 播放 URL 失败: $e');
      debugPrint('堆栈: $stackTrace');
      // ✅ 关键修复：向上抛出。旧实现吞掉异常，调用方会死等
      // duration > 0 直到超时，错误被完全隐藏。
      rethrow;
    }
  }

  @override
  Future<void> setUrlWithoutPlay(String url, {bool isVideo = false}) async {
    if (!_isInitialized || _audioPlayer == null) return;
    _cancelInterruptionResume();
    try {
      debugPrint('🎵 准备加载 URL（不播放）: $url');
      
      // ✅ 关键修复：在播放前激活音频会话
      try {
        final session = await AudioSession.instance;
        await session.setActive(true);
        debugPrint('✅ 音频会话已激活');
      } catch (e) {
        debugPrint('⚠️ 激活音频会话失败: $e');
      }
      
      // ✅ 关键修复：确保音量为最大值
      await _audioPlayer!.setVolume(1.0);
      debugPrint('🔊 设置音量为 1.0');
      
      await _audioPlayer!.setUrl(url);
      debugPrint('🎵 URL 加载成功，持续时间: ${_audioPlayer!.duration}');
    } catch (e, stackTrace) {
      debugPrint('❌ 加载 URL 失败: $e');
      debugPrint('堆栈: $stackTrace');
      // ✅ 同上：异常必须上抛，否则上层会把失败当成"加载成功但无时长"
      rethrow;
    }
  }

  @override
  Future<void> play() async {
    if (!_isInitialized || _audioPlayer == null) return;

    // ✅ 关键修复：播放前先确保音频会话处于激活状态
    // （被打断后会话可能已失效，不重新激活底层不会出声）
    await _ensureAudioSessionActive();

    debugPrint('▶️ 发送播放请求...');

    // ⚠️ 关键：just_audio 的 play() 返回的 Future 要等到"暂停/播放结束"才完成，
    // 这里绝不能 await，否则调用方会被长时间挂起（表现出来就是按了播放键没反应）
    _audioPlayer!.play().catchError((Object e) {
      debugPrint('❌ just_audio.play() 异常: $e');
      if (!(_audioPlayer?.playing ?? false)) {
        _broadcastState(PlayerState.paused);
      }
    });
    debugPrint('✅ 播放请求已发送, playing=${_audioPlayer!.playing}');
  }

  @override
  Future<bool> resumeAndVerify({
    Duration timeout = const Duration(seconds: 6),
  }) async {
    if (!_isInitialized || _audioPlayer == null) return false;
    final player = _audioPlayer!;

    // 已经在播放且数据源仍然有效，直接认为恢复成功
    if (player.playing && player.processingState != ProcessingState.idle) {
      debugPrint('✅ 播放器已在播放中，无需恢复');
      return true;
    }

    await play();

    // ✅ 轮询校验是否真正开始播放：
    // - player.playing 变回 false：音频会话激活失败，底层直接放弃了本次播放
    // - processingState 回到 idle：流式数据源已失效（需要上层重建音频流）
    final deadline = DateTime.now().add(timeout);
    var lastPosition = player.position;

    while (DateTime.now().isBefore(deadline)) {
      await Future.delayed(const Duration(milliseconds: 200));

      if (!player.playing) {
        debugPrint('❌ 播放请求被底层回滚（音频会话激活失败）');
        return false;
      }
      if (player.processingState == ProcessingState.idle) {
        debugPrint('❌ 播放器数据源已失效（回到 idle 状态）');
        return false;
      }
      if (player.position > lastPosition) {
        debugPrint('✅ 播放已恢复，当前位置: ${player.position}');
        return true;
      }
      lastPosition = player.position;
    }

    final ok = player.playing && player.processingState != ProcessingState.idle;
    debugPrint(ok ? '⚠️ 播放器已进入播放状态但位置未推进' : '❌ 恢复播放超时');
    return ok;
  }

  @override
  Future<void> pause() async {
    if (!_isInitialized || _audioPlayer == null) return;

    debugPrint('⏸️ 调用 just_audio.pause()...');
    try {
      await _audioPlayer!.pause();
    } catch (e) {
      debugPrint('⚠️ 暂停失败: $e');
    }
    debugPrint('✅ just_audio.pause() 调用完成, playing=${_audioPlayer!.playing}');

    // ✅ 立即广播暂停状态
    _broadcastState(PlayerState.paused);
  }

  @override
  Future<void> stop() async {
    if (!_isInitialized || _audioPlayer == null) return;
    _cancelInterruptionResume();
    try {
      await _audioPlayer!.stop();
    } catch (e) {
      debugPrint('⚠️ 停止播放失败: $e');
    }
    _broadcastState(PlayerState.idle);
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
}
