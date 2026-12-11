import 'dart:async';

/// 音频播放器抽象基类
abstract class AudioPlayerServiceBase {
  // Stream controllers - abstract getters, implemented by subclasses
  Stream<PlayerState> get playbackStateStream;
  Stream<Duration> get positionStream;
  Stream<Duration> get durationStream;
  Stream<int> get currentIndexStream;
  Stream<void> get completeStream;

  bool get isInitialized;
  bool get isPlaying;
  Duration get currentPosition;
  Duration get duration;
  int get currentIndex;

  /// 最近一次广播的播放器状态
  /// 用于恢复播放前判断播放器/数据源是否仍然可用
  PlayerState get state;

  /// ✅ 系统音频打断（来电、其他应用抢占焦点等）开始时的回调
  ///
  /// 由 AppProvider 注册，用于记录“本次暂停来自系统打断”。
  /// 只有确实被打断过，才允许在打断结束后自动续播。
  void Function()? onInterruptionBegan;

  /// ✅ 系统音频打断（来电、其他应用释放焦点等）结束时的回调
  ///
  /// 由 AppProvider 注册，用于实现“打断结束后自动续播”。
  /// 拔出耳机（becomingNoisy）等用户意图场景不会触发。
  void Function()? onInterruptionEnded;

  /// 确保播放器已初始化（解决异步初始化竞态条件）
  Future<void> ensureInitialized();

  /// 恢复播放并校验是否真正开始播放
  ///
  /// 来电、音频焦点丢失等打断后，音频会话可能已经失效；
  /// 流式播放的数据源也可能已经断开。调用方需要知道恢复是否真的成功，
  /// 失败时应重建音频流，而不是停留在"按了播放键没反应"的状态。
  Future<bool> resumeAndVerify({
    Duration timeout = const Duration(seconds: 6),
  });

  Future<void> playFile(String filePath, {bool isVideo = false});
  Future<void> playUrl(String url, {bool isVideo = false});
  
  /// ✅ 新增：加载URL但不自动播放（用于断网续播场景）
  Future<void> setUrlWithoutPlay(String url, {bool isVideo = false});
  
  Future<void> play();
  Future<void> pause();
  Future<void> stop();
  Future<void> seek(Duration position);
  Future<void> seekForward(Duration duration);
  Future<void> seekBackward(Duration duration);
  Future<void> playNext();
  Future<void> playPrevious();
  Future<void> setVolume(double volume);
  Future<void> setSpeed(double speed);
  Future<void> dispose();
}

/// 播放器状态枚举
enum PlayerState { idle, loading, playing, paused, completed }
