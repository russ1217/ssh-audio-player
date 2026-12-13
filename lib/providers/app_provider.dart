import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';
import '../models/ssh_config.dart';
import '../models/media_file.dart';
import '../models/playlist.dart';
import '../models/playlist_repeat_mode.dart';
import '../services/ssh_service.dart';
import '../services/database_service.dart';
import '../services/audio_player_service.dart';
import '../services/audio_player_base.dart';
import '../services/timer_service.dart';
import '../services/streaming_audio_service.dart';
import '../services/background_service.dart';
import '../services/storage_permission_service.dart';
import '../services/network_monitor_service.dart';
import '../services/audio_cache_service.dart';
import '../services/playlist_transfer_service.dart';

class AppProvider extends ChangeNotifier {
  final SSHService _sshService = SSHService();
  final DatabaseService _databaseService = DatabaseService();
  final AudioPlayerServiceBase _audioPlayerService = createAudioPlayerService();
  final StreamingAudioService _streamingService = StreamingAudioService();
  final TimerService _timerService = TimerService();
  final StoragePermissionService _permissionService = StoragePermissionService();
  final NetworkMonitorService _networkMonitor = NetworkMonitorService();

  // ✅ 新增：本地文件模式标志
  bool _isLocalMode = false; // true=本地文件, false=SSH远程文件

  // SSH 状态
  List<SSHConfig> _sshConfigs = [];
  SSHConfig? _activeSSHConfig;
  bool _isSSHConnected = false;

  // 文件浏览
  List<MediaFile> _currentFiles = [];
  String _currentPath = '/';
  bool _isLoading = false;
  
  // ✅ 新增：用于强制刷新文件列表的计数器
  int _refreshCounter = 0;

  // ✅ 目录加载令牌：并发加载时只保留最新一轮结果
  int _loadToken = 0;

  // Getters
  bool get isLocalMode => _isLocalMode;

  // 播放列表
  String? _currentPlaylistId; // ✅ 当前播放列表ID，用于按列表记录断点
  final List<MediaFile> _playlist = [];
  int _currentIndex = 0;
  MediaFile? _currentPlayingFile; // 当前正在播放的文件
  
  // ✅ 新增：播放模式支持
  PlaylistRepeatMode _repeatMode = PlaylistRepeatMode.off; // 默认正常播放
  List<int> _shuffleIndices = []; // 随机播放时的索引映射

  // 音频预缓存：当前曲目 + 下一条曲目
  late final AudioCacheService _cacheService = AudioCacheService(_sshService);

  // 播放列表导出 / 导入（设置页使用）
  late final PlaylistTransferService _playlistTransferService =
      PlaylistTransferService(_databaseService);

  /// 已保存播放列表的变化序号，供“已保存”页面精确刷新
  final ValueNotifier<int> _playlistsRevision = ValueNotifier<int>(0);
  bool _isPrecaching = false;
  int _precacheToken = 0; // 每轮预缓存的令牌，用于作废旧轮次
  int _cacheFileCount = 0;
  bool _isPlayingFromCache = false; // 当前播放源是否为本地缓存文件

  // ✅ 防重入：SSH 断开事件可能被多条链路同时触发
  bool _handlingSSHDisconnect = false;
  // ✅ 前台服务只需启动一次，避免每次播放都等 800ms
  bool _foregroundServiceStarted = false;

  // 播放器状态
  bool _isPlaying = false;
  Duration _position = Duration.zero;
  Duration _duration = Duration.zero;

  // ✅ MediaSession（蓝牙/车机）上报状态
  String? _lastReportedMetadataTitle; // 最近一次上报的曲目标题
  int _lastReportedMetadataDurationMs = 0; // 最近一次上报的曲目时长，用于去重
  DateTime _lastMediaSessionPositionPush =
      DateTime.fromMillisecondsSinceEpoch(0); // 位置上报节流时间戳

  // Getters
  SSHService get sshService => _sshService;
  DatabaseService get databaseService => _databaseService;
  PlaylistTransferService get playlistTransferService =>
      _playlistTransferService;
  ValueNotifier<int> get playlistsRevision => _playlistsRevision;
  AudioPlayerServiceBase get audioPlayerService => _audioPlayerService;
  TimerService get timerService => _timerService;

  List<SSHConfig> get sshConfigs => _sshConfigs;
  SSHConfig? get activeSSHConfig => _activeSSHConfig;
  bool get isSSHConnected => _isSSHConnected;
  bool get shouldResumeAfterReconnect => _needResumeOnReconnect; // ✅ 暴露恢复标志（使用新的变量名）
  List<MediaFile> get currentFiles => _currentFiles;
  String get currentPath => _currentPath;
  bool get isLoading => _isLoading;
  int get refreshCounter => _refreshCounter;
  List<MediaFile> get playlist => _playlist;
  int get currentIndex => _currentIndex;
  MediaFile? get currentPlayingFile => _currentPlayingFile;
  bool get isPlaying => _isPlaying;
  /// ✅ 播放器的真实播放状态（与界面状态 _isPlaying 可能短暂不同步）
  bool get isActuallyPlaying => _audioPlayerService.isPlaying;
  Duration get position => _position;
  Duration get duration => _duration;
  
  // ✅ 播放模式 getters
  PlaylistRepeatMode get repeatMode => _repeatMode;

  AppProvider() {
    _init();
    _setupStreamingServiceListener();
    _setupNetworkMonitor();
  }

  Future<void> _init() async {
    await _cacheService.init();
    _cacheFileCount = _cacheService.fileCount;
    await _loadSSHConfigs();
    _setupSSHHeartbeatListener();
    _setupAudioPlayerListeners();
    _setupTimerListeners();
    // ✅ 移除：不再在初始化时恢复播放位置，改为在打开播放列表时恢复
    // _restoreLastPlayedPosition();
  }

  /// 设置网络状态监控
  void _setupNetworkMonitor() {
    debugPrint('🌐 设置网络状态监控...');
    
    // 初始化网络监控服务
    _networkMonitor.initialize();
    
    // 监听网络状态变化
    _networkMonitor.onNetworkChanged = (isConnected) {
      debugPrint('🔄 网络状态变化: ${isConnected ? "已连接" : "已断开"}');
      
      if (!isConnected) {
        // 网络断开
        _handleNetworkDisconnected();
      } else {
        // 网络恢复
        _handleNetworkReconnected();
      }
    };
    
    debugPrint('✅ 网络状态监控已设置');
  }

  /// 处理网络断开
  void _handleNetworkDisconnected() {
    debugPrint('⚠️ 网络已断开（仅供参考，不触发重连）');
    
    // ✅ 关键修改：本地模式下完全不受网络影响，直接返回
    if (_isLocalMode) {
      debugPrint('ℹ️ 本地模式，网络断开不影响播放');
      return;
    }
    
    // SSH模式下才需要关注网络状态
    // ✅ 注意：不要求 _isPlaying 仍为 true——断流后播放器可能已经自行进入 idle
    if (_currentPlayingFile != null && !_userManuallyPaused) {
      // ✅ 记录断点并标记待恢复：网络恢复后自动续播（与来电打断一致，无需手动按键）
      final playerPosition = _audioPlayerService.currentPosition;
      final breakPosition =
          playerPosition > Duration.zero ? playerPosition : _position;
      if (breakPosition > Duration.zero) {
        _playbackPositionBeforeDisconnect = breakPosition;
        _position = breakPosition;
      }
      if (!_isPlayingFromCache) {
        _needResumeOnReconnect = true;
      }
      debugPrint('💾 网络断开：记录断点 $_playbackPositionBeforeDisconnect，'
          '缓存播放=$_isPlayingFromCache，等待网络恢复自动续播');
    }
  }

  /// 处理网络恢复
  Future<void> _handleNetworkReconnected() async {
    debugPrint('✅ 网络已恢复，立即检查SSH连接状态...');
    
    // ✅ 关键修复：本地模式下完全不受网络影响，直接返回
    if (_isLocalMode) {
      debugPrint('ℹ️ 本地模式，网络恢复不影响播放，跳过SSH检查');
      return;
    }
    
    // ✅ 关键改进：网络恢复时立即检查SSH连接并尝试重连
    // 虽然connectivity_plus可能检测不到VPN，但能检测到基础网络变化
    // 这通常意味着VPN也在重连，所以应该立即检查SSH状态
    if (_activeSSHConfig != null) {
      debugPrint('🔍 SSH模式下，验证SSH连接有效性...');
      
      // ✅ 关键改进：增加重试机制，应对网络刚恢复时的不稳定
      int retryCount = 0;
      const maxRetries = 3;
      bool success = false;
      
      while (retryCount < maxRetries && !success) {
        if (retryCount > 0) {
          final delaySeconds = 2 * retryCount; // 第1次等2秒，第2次等4秒
          debugPrint('⏳ 等待$delaySeconds秒后重试SSH检查（${retryCount + 1}/$maxRetries）...');
          await Future.delayed(Duration(seconds: delaySeconds));
        }
        
        debugPrint('🔄 SSH连接检查尝试 (${retryCount + 1}/$maxRetries)...');
        success = await _sshService.checkAndReconnectIfNeeded();
        
        if (!success) {
          retryCount++;
          debugPrint('❌ SSH检查/重连失败（尝试 $retryCount/$maxRetries）');
        }
      }
      
      if (success) {
        debugPrint('✅ SSH连接正常或重连成功');
        _isSSHConnected = true;
        notifyListeners();
        
        // 如果需要恢复播放
        if (_needResumeOnReconnect && _currentPlayingFile != null) {
          // ✅ 关键修复：如果用户主动暂停，不要自动恢复播放
          if (_userManuallyPaused) {
            debugPrint('⚠️ 用户已主动暂停，网络恢复后不自动恢复播放，保留暂停状态');
            _needResumeOnReconnect = false;
          } else {
            debugPrint('🔄 网络恢复，准备恢复播放...');
            await Future.delayed(const Duration(milliseconds: 500));
            await _resumePlaybackAfterReconnect();
          }
        }

        // ✅ 网络恢复后补齐预缓存（当前曲目 + 下一条）
        // 延迟启动，避免与恢复播放争夺带宽
        Future.delayed(const Duration(seconds: 15), () {
          if (!_isPlaying || _currentPlayingFile == null) return;
          unawaited(_startPrecaching());
        });
      } else {
        debugPrint('⚠️ SSH重连失败或无配置（已尝试 $maxRetries 次），将由心跳检测继续重试');
        _isSSHConnected = false;
        notifyListeners();
      }
    } else {
      debugPrint('ℹ️ 无SSH配置，跳过SSH检查');
    }
  }

  /// 设置流式服务 SSH 断开监听
  void _setupStreamingServiceListener() {
    _streamingService.onSshDisconnected = () {
      debugPrint('🔄 流式服务检测到 SSH 断开，准备恢复播放...');
      // 流式服务的 SSH 断开，触发自动恢复
      // ✅ 不要求 _isPlaying 仍为 true：断流后播放器可能已经自行进入 idle
      if (_currentPlayingFile != null && !_userManuallyPaused) {
        _handleSSHDisconnected();
      }
    };
  }

  /// 确保 SSH 连接有效（自动重连）
  ///
  /// ✅ 关键修复：所有步骤都加了超时与异常保护。
  /// 旧实现不带超时且会让 reconnect() 的异常向上抛出，
  /// 导致用户点播放键后长时间无响应甚至直接失败。
  Future<bool> _ensureSSHConnection() async {
    const checkTimeout = Duration(seconds: 8);
    const reconnectTimeout = Duration(seconds: 25);

    try {
      if (!_sshService.isConnected) {
        if (_activeSSHConfig == null) {
          debugPrint('⚠️ 无 SSH 配置，无法建立连接');
          _isSSHConnected = false;
          return false;
        }
        debugPrint('🔄 SSH 未连接，尝试重连...');
        final ok = await _sshService
            .reconnect()
            .timeout(reconnectTimeout, onTimeout: () => false);
        _isSSHConnected = ok;
        return ok;
      }

      final isValid = await _sshService
          .checkConnection()
          .timeout(checkTimeout, onTimeout: () => false);

      if (!isValid && _activeSSHConfig != null) {
        debugPrint('🔄 SSH 连接已失效，尝试重连...');
        final ok = await _sshService
            .reconnect()
            .timeout(reconnectTimeout, onTimeout: () => false);
        _isSSHConnected = ok;
        return ok;
      }

      return isValid;
    } catch (e) {
      debugPrint('❌ 确保 SSH 连接失败: $e');
      _isSSHConnected = false;
      return false;
    }
  }

  /// 设置 SSH 心跳检测监听
  void _setupSSHHeartbeatListener() {
    _sshService.connectionStatusStream.listen((isConnected) {
      _isSSHConnected = isConnected;
      if (!isConnected) {
        debugPrint('⚠️ SSH 连接已断开');
        // SSH 断开时，如果仍在播放列表中，尝试自动恢复
        // ✅ 不要求 _isPlaying 仍为 true：断流后播放器可能已经自行进入 idle
        if (_currentPlayingFile != null && !_userManuallyPaused) {
          debugPrint('🔄 心跳检测：SSH 断开，准备断网恢复');
          _handleSSHDisconnected();
        }
      } else {
        debugPrint('✅ SSH 连接已恢复');
        // SSH 重连成功后，如果之前正在播放，自动恢复播放
        if (_needResumeOnReconnect) {
          // ✅ 关键修复：如果用户主动暂停，不进行自动恢复
          if (_userManuallyPaused) {
            debugPrint('⚠️ 用户已主动暂停，网络恢复后不自动恢复播放');
            _needResumeOnReconnect = false;
          } else {
            debugPrint('🔄 心跳重连成功，自动续播');
            unawaited(_resumePlaybackAfterReconnect());
          }
        }
      }
      notifyListeners();
    });
  }

  // ✅ 简化状态管理：只使用必要的标志位
  bool _needResumeOnReconnect = false; // 唯一标志位：是否需要在重连后恢复播放
  Duration? _playbackPositionBeforeDisconnect; // 断点位置（不清除，直到下次断开时覆盖）
  bool _isResuming = false; // 正在执行恢复流程（防止并发）
  bool _autoResumePending = false; // 自动续播已排队，避免来电结束事件重复触发
  bool _systemInterrupted = false; // 本次暂停来自系统打断（来电/焦点丢失），可自动续播
  bool _userManuallyPaused = false; // 用户主动暂停标记
  Timer? _resumeRetryTimer; // 自动续播失败后的重试定时器
  int _resumeRetryCount = 0; // 连续自动续播失败次数

  /// SSH 断开时保存播放状态并停止播放
  Future<void> _handleSSHDisconnected() async {
    // ✅ 防重入：断网时心跳、网络监听、播放器异常可能同时触发，
    // 重复执行会把已经重建好的断点位置再覆盖/清空
    if (_handlingSSHDisconnect) {
      debugPrint('⏳ 已在处理 SSH 断开事件，跳过重复触发');
      return;
    }
    _handlingSSHDisconnect = true;
    try {
      debugPrint('🔍 _handleSSHDisconnected 被调用, _userManuallyPaused=$_userManuallyPaused, _isLocalMode=$_isLocalMode');
      
      // ✅ 关键修复：本地模式下不应该触发SSH断开处理
      if (_isLocalMode) {
        debugPrint('ℹ️ 本地模式，忽略SSH断开事件');
        return;
      }
      
      // ✅ 防御性检查：如果用户主动暂停，不需要恢复
      if (_userManuallyPaused) {
        debugPrint('⚠️ 用户已主动暂停，不进行断网恢复准备');
        _needResumeOnReconnect = false;
        return;
      }
      
      // ✅ 获取当前播放位置（播放器已因断流归零时回退到 UI 记录的位置）
      final playerPosition = _audioPlayerService.currentPosition;
      final currentPosition =
          playerPosition > Duration.zero ? playerPosition : _position;
      if (currentPosition > Duration.zero) {
        _playbackPositionBeforeDisconnect = currentPosition;
        debugPrint('💾 保存断点位置: $_playbackPositionBeforeDisconnect');
      } else if (_playbackPositionBeforeDisconnect == null) {
        // ✅ 已有断点时不覆盖，避免重复触发把断点弄丢
        debugPrint('⚠️ 播放器位置无效 ($currentPosition)，无法保存断点');
        _needResumeOnReconnect = false;
        return;
      }
      
      // ✅ 设置恢复标志
      _needResumeOnReconnect = true;
      
      // ✅ 停止当前播放（SSH 已断开，流式服务无法工作）
      try {
        await _audioPlayerService.stop();
        await _streamingService.stop();
      } catch (e) {
        debugPrint('⚠️ 停止播放异常（可忽略）: $e');
      }
      _isPlaying = false;
      
      debugPrint('ℹ️ 已准备好在 SSH 重连后恢复播放');
      notifyListeners();
    } finally {
      _handlingSSHDisconnect = false;
    }
  }

  /// SSH 重连后恢复播放
  Future<void> _resumePlaybackAfterReconnect() async {
    debugPrint('🔍 _resumePlaybackAfterReconnect 被调用, _needResumeOnReconnect=$_needResumeOnReconnect, _isResuming=$_isResuming, _isLocalMode=$_isLocalMode');
    
    // ✅ 关键修复：本地模式下不应该触发恢复逻辑
    if (_isLocalMode) {
      debugPrint('ℹ️ 本地模式，跳过SSH恢复逻辑');
      _needResumeOnReconnect = false;
      return;
    }
    
    // ✅ 防止并发执行
    if (_isResuming) {
      debugPrint('⚠️ 已经在恢复播放中，跳过重复调用');
      return;
    }

    // ✅ 用户主动暂停：清除恢复请求，不自动续播
    if (_userManuallyPaused) {
      debugPrint('⏸️ 用户已主动暂停，跳过自动恢复');
      _needResumeOnReconnect = false;
      _playbackPositionBeforeDisconnect = null;
      return;
    }

    // ✅ 检查是否需要恢复
    if (!_needResumeOnReconnect) {
      debugPrint('⚠️ 没有待处理的恢复请求，跳过');
      return;
    }
    
    // ✅ 检查是否有有效的断点位置
    if (_playbackPositionBeforeDisconnect == null || _playbackPositionBeforeDisconnect! <= Duration.zero) {
      debugPrint('⚠️ 没有有效的断点位置，跳过恢复');
      _needResumeOnReconnect = false;
      return;
    }
    
    // ✅ 检查是否有正在播放的文件
    if (_currentPlayingFile == null) {
      debugPrint('⚠️ 没有正在播放的文件，跳过恢复');
      _needResumeOnReconnect = false;
      return;
    }

    // ✅ 当前仍在真实推进时才跳过（playing 标志为 true 但位置卡住，说明数据源已断流）
    if (_isPlaying && _audioPlayerService.isPlaying) {
      final posBefore = _audioPlayerService.currentPosition;
      await Future.delayed(const Duration(milliseconds: 800));
      final posAfter = _audioPlayerService.currentPosition;
      if (posAfter > posBefore) {
        debugPrint('ℹ️ 当前播放位置仍在推进（$posBefore → $posAfter），清除恢复标志');
        _needResumeOnReconnect = false;
        _playbackPositionBeforeDisconnect = null;
        return;
      }
      debugPrint('⚠️ 播放位置卡在 $posAfter（播放标志仍为 true），判定为断流，重建数据源');
    }
    
    // ✅ 设置恢复进行中标志
    _isResuming = true;

    try {
      // ✅ 关键修复：立即捕获断点位置和文件到局部变量，防止被其他地方修改
      final restorePosition = _playbackPositionBeforeDisconnect!;
      final fileToPlay = _currentPlayingFile!;

      debugPrint('🎯 开始恢复播放，目标位置: $restorePosition, 文件: ${fileToPlay.name}');

      // ✅ 更新 MediaSession 元数据（蓝牙设备显示曲目名称）
      _updateMediaSessionMetadata(fileToPlay);

      // ✅ 统一复用"重建流式播放"流程（与用户手动恢复完全一致）
      final success = await _restartStreamingPlayback(fileToPlay, restorePosition);
      _isPlaying = success;

      if (success) {
        _needResumeOnReconnect = false;
        _playbackPositionBeforeDisconnect = null;
        _resumeRetryCount = 0;
        _resumeRetryTimer?.cancel();
        _updateMediaSessionPlaybackState(isPlaying: true);
        debugPrint('✅ 恢复播放成功');
      } else {
        _updateMediaSessionPlaybackState(isPlaying: false);
        debugPrint('❌ 恢复播放失败，保留断点并稍后重试');
        _scheduleResumeRetry();
      }
    } catch (e) {
      debugPrint('❌ 恢复播放失败: $e');
      _isPlaying = false;
    } finally {
      // ✅ 关键修复：在finally中清理临时状态
      _isResuming = false;
      debugPrint('🧹 清理恢复状态标志 (_isResuming=false)');
    }

    notifyListeners();
  }

  /// ✅ 自动续播失败后的有限次重试
  ///
  /// 网络刚恢复时 SSH 隧道往往还不稳定，一次重建失败不代表无法恢复；
  /// 这里按递增间隔重试，成功或超过上限后停止，避免无限循环。
  void _scheduleResumeRetry() {
    if (_resumeRetryTimer?.isActive == true) return;
    if (_resumeRetryCount >= 5) {
      debugPrint('⚠️ 自动续播重试已达上限（$_resumeRetryCount 次），停止重试');
      return;
    }
    _resumeRetryCount++;
    final delay = Duration(seconds: 5 * _resumeRetryCount);
    debugPrint('⏰ 将在 ${delay.inSeconds}s 后重试自动续播（第 $_resumeRetryCount 次）');
    _resumeRetryTimer = Timer(delay, () {
      if (!_needResumeOnReconnect || _userManuallyPaused) return;
      unawaited(_resumePlaybackAfterReconnect());
    });
  }

  /// ✅ 系统音频打断（来电、其他应用抢占焦点）结束后自动续播
  ///
  /// 触发来源：audio_session 中断结束事件；若 Kotlin 侧持有焦点，
  /// 则由原生 AUDIOFOCUS_GAIN 通过 MethodChannel 触发 handleSystemFocusGained。
  /// 用户主动暂停时不续播；恢复失败（如同时断网）则保留断点，
  /// 等网络/SSH 恢复后由重连链路继续。
  Future<void> _handleInterruptionEnded() async {
    if (!_systemInterrupted) {
      debugPrint('ℹ️ 本次暂停不是系统打断，忽略打断结束事件');
      return;
    }
    if (_userManuallyPaused) {
      debugPrint('⏸️ 用户已主动暂停，中断结束不自动续播');
      _systemInterrupted = false;
      return;
    }
    final file = _currentPlayingFile;
    if (file == null) {
      debugPrint('ℹ️ 没有正在播放的文件，中断结束不续播');
      _systemInterrupted = false;
      return;
    }
    if (_isPlaying || _audioPlayerService.isPlaying) {
      debugPrint('ℹ️ 中断结束后已在播放，跳过自动续播');
      _systemInterrupted = false;
      return;
    }
    if (_isResuming || _autoResumePending) {
      debugPrint('ℹ️ 自动续播已在执行中，忽略重复请求');
      return;
    }

    // 从记录到执行只处理一次
    _systemInterrupted = false;
    _autoResumePending = true;
    try {
      debugPrint('🎧 音频打断结束，准备自动续播: ${file.name}');
      // 给系统释放音频焦点留出时间
      await Future.delayed(const Duration(seconds: 2));

      if (_userManuallyPaused ||
          _currentPlayingFile?.path != file.path ||
          _isPlaying ||
          _audioPlayerService.isPlaying) {
        debugPrint('ℹ️ 自动续播前置条件已变化，取消本次续播');
        return;
      }

      final playerPosition = _audioPlayerService.currentPosition;
      final restorePosition =
          playerPosition > Duration.zero ? playerPosition : _position;
      if (restorePosition > Duration.zero) {
        _playbackPositionBeforeDisconnect = restorePosition;
      }

      await _resumePlayback();

      if (_isPlaying) {
        _needResumeOnReconnect = false;
        _playbackPositionBeforeDisconnect = null;
        _resumeRetryCount = 0;
        _resumeRetryTimer?.cancel();
        debugPrint('✅ 打断结束自动续播成功');
      } else if (!_isLocalMode) {
        _needResumeOnReconnect = true;
        debugPrint('⚠️ 自动续播未成功（SSH/网络可能不可用），保留断点稍后重试');
        _scheduleResumeRetry();
      }
    } catch (e, stackTrace) {
      debugPrint('❌ 自动续播失败: $e');
      debugPrint('📚 堆栈: $stackTrace');
    } finally {
      _autoResumePending = false;
    }
  }

  /// ✅ 公开入口：原生层检测到音频焦点恢复时调用
  Future<void> handleSystemFocusGained() async {
    debugPrint('🎯 原生层通知：音频焦点已恢复');
    await _handleInterruptionEnded();
  }

  /// 停止播放
  Future<void> stopPlayback() async {
    debugPrint('🛑 开始停止播放...');
    
    // ✅ 分开 try：任一资源停止失败都不能阻断后续清理，
    // 否则会留下“半停止”状态（例如服务停了但 UI 还显示播放中）
    try {
      await _audioPlayerService.stop();
    } catch (e) {
      debugPrint('⚠️ 停止播放器异常（可忽略）: $e');
    }
    try {
      await _streamingService.stop();
    } catch (e) {
      debugPrint('⚠️ 停止流式服务异常（可忽略）: $e');
    }
    
    _isPlaying = false;
    _currentPlayingFile = null;
    _isPlayingFromCache = false;
    _stopPrecaching();
    
    // ✅ 关键修复：停止播放时清除所有恢复标志
    _userManuallyPaused = false;
    _systemInterrupted = false;
    _needResumeOnReconnect = false;
    _playbackPositionBeforeDisconnect = null;
    debugPrint('🛑 停止播放，清除所有恢复标志');
    
    // ✅ 更新 MediaSession 播放状态为停止
    _updateMediaSessionPlaybackState(isPlaying: false);
    
    // ✅ 关键修复：停止后台前台服务，防止杀掉app后继续播放
    try {
      await BackgroundService.stop();
      // ✅ 服务已停止，下次播放需要重新启动
      _foregroundServiceStarted = false;
      debugPrint('🛑 后台服务已停止');
    } catch (e) {
      debugPrint('⚠️ 停止后台服务失败: $e');
    }
    
    notifyListeners();
    debugPrint('✅ 停止播放完成');
  }

  void _setupAudioPlayerListeners() {
    // ✅ 系统音频打断开始 → 记录本次暂停来自系统（只有此时才允许自动续播）
    _audioPlayerService.onInterruptionBegan = () {
      _systemInterrupted = true;
      debugPrint('🎧 已记录系统打断标记，等待打断结束后自动续播');
    };

    // ✅ 系统音频打断结束 → 自动续播（来电结束后无需手动按播放键）
    _audioPlayerService.onInterruptionEnded = () {
      unawaited(_handleInterruptionEnded());
    };

    _audioPlayerService.playbackStateStream.listen((state) {
      // ✅ 关键修复：根据实际播放器状态同步 _isPlaying
      // 但要避免与用户操作产生竞争，只在以下情况更新：
      // 1. 播放器真正开始播放（playing状态）
      // 2. 播放器完成或停止（completed/idle状态）
      // 3. 其他状态（paused/buffering/loading）不改变 _isPlaying
      
      final wasPlaying = _isPlaying;
      
      if (state == PlayerState.playing) {
        // ✅ 关键修复：如果用户主动暂停，即使播放器状态变为playing，也要立即暂停
        if (_userManuallyPaused) {
          debugPrint('⚠️ [防御性编程] 检测到播放器自动恢复播放，但用户已暂停，立即暂停');
          _audioPlayerService.pause();
          _isPlaying = false;
          debugPrint('📊 播放器状态变化（用户暂停保护）: $state, isPlaying: $wasPlaying → $_isPlaying (保持暂停)');
        } else {
          // 播放器真正开始播放
          _isPlaying = true;
          debugPrint('📊 播放器状态变化（开始播放）: $state, isPlaying: $wasPlaying → $_isPlaying');
        }
      } else if (state == PlayerState.paused) {
        // ✅ 关键修复：暂停状态必须同步到 _isPlaying。
        // 来电、音频焦点丢失、拔出耳机等"外部打断"会让播放器自行暂停，
        // 如果不同步，界面仍然显示"播放中"，用户点播放键实际执行的是暂停，
        // 表现出来就是"被打断后再按播放键无法恢复"。
        _isPlaying = false;
        debugPrint('📊 播放器状态变化（暂停）: $state, isPlaying: $wasPlaying → $_isPlaying');
      } else if (state == PlayerState.completed || state == PlayerState.idle) {
        // 播放完成或停止
        _isPlaying = false;
        debugPrint('📊 播放器状态变化（完成/停止）: $state, isPlaying: $wasPlaying → $_isPlaying');
      } else {
        // paused/buffering/loading 状态不改变 _isPlaying
        debugPrint('📊 播放器状态（保持_isPlaying不变）: $state, isPlaying: $_isPlaying');
      }
      
      // ✅ 更新 MediaSession 播放状态
      _updateMediaSessionPlaybackState(isPlaying: _isPlaying);
      
      notifyListeners();
    });


    _audioPlayerService.positionStream.listen((position) {
      _position = position;
      
      // ✅ 按时间节流上报（原来的 position.inSeconds % 1 == 0 恒为真，
      // 等于每 200ms 就推一次，蓝牙/车机会一直重绘进度条）
      if (_isPlaying) {
        final now = DateTime.now();
        if (now.difference(_lastMediaSessionPositionPush) >=
            const Duration(seconds: 1)) {
          _lastMediaSessionPositionPush = now;
          _updateMediaSessionPosition();
        }
      }
      
      notifyListeners();
    });

    _audioPlayerService.durationStream.listen((duration) {
      _duration = duration;
      // ✅ 流式播放的总时长要等解析文件头/Content-Length 后才知道，
      // 开始播放时推的是上一曲的时长，这里在拿到真实时长后补发，
      // 否则蓝牙/车机会一直显示错误的曲目时长
      _refreshMediaSessionMetadataIfNeeded();
      notifyListeners();
    });

    _audioPlayerService.currentIndexStream.listen((index) {
      _currentIndex = index;
      notifyListeners();
    });
  }

  void _setupTimerListeners() {
    _timerService.countdownUpdateStream.listen((_) {
      _updateMediaSessionPosition();
    });

    _timerService.timerCompleteStream.listen((type) {
      unawaited(_onTimerComplete(type));
    });
    
    _audioPlayerService.completeStream.listen((_) {
      _onFileComplete();
    });
  }

  void _onFileComplete() {
    // 播放自然结束：清除可能残留的断网/打断恢复标志，避免之后被误触发
    _needResumeOnReconnect = false;
    _systemInterrupted = false;
    _playbackPositionBeforeDisconnect = null;
    _timerService.incrementPlayedFiles();
    playNextInPlaylist();
  }

  Future<void> _onTimerComplete(TimerType type) async {
    debugPrint('⏰ 定时结束（$type），停止播放并清理状态');
    // ✅ 关键修复：旧实现只发 stop() 不 await，且不清当前曲目/MediaSession，
    // 定时结束后会残留“正在播放”的系统通知与幽灵播放器状态。
    try {
      await _audioPlayerService.stop();
      await _streamingService.stop();
    } catch (e) {
      debugPrint('⚠️ 定时停止播放异常（可忽略）: $e');
    }
    _stopPrecaching();
    _isPlaying = false;
    _currentPlayingFile = null;
    _isPlayingFromCache = false;
    // 定时结束不应在下次启动时被当成“断网待恢复”
    _needResumeOnReconnect = false;
    _systemInterrupted = false;
    _playbackPositionBeforeDisconnect = null;
    _updateMediaSessionPlaybackState(isPlaying: false);
    notifyListeners();
  }

  // SSH 配置管理
  Future<void> _loadSSHConfigs() async {
    try {
      _sshConfigs = await _databaseService.getSSHConfigs();
      notifyListeners();
    } catch (e) {
      debugPrint('加载 SSH 配置失败: $e');
    }
  }

  /// 恢复上次播放位置

  Future<void> addSSHConfig(SSHConfig config) async {
    await _databaseService.insertSSHConfig(config);
    await _loadSSHConfigs();
  }

  Future<void> updateSSHConfig(SSHConfig config) async {
    await _databaseService.updateSSHConfig(config);
    await _loadSSHConfigs();
  }

  Future<void> deleteSSHConfig(String id) async {
    await _databaseService.deleteSSHConfig(id);
    if (_activeSSHConfig?.id == id) {
      await disconnectSSH();
    }
    await _loadSSHConfigs();
  }

  /// ✅ 强制重置加载状态（用于修复UI卡住的问题）
  void resetLoadingState() {
    if (_isLoading) {
      debugPrint('⚠️ 强制重置加载状态');
      _isLoading = false;
      notifyListeners();
    }
  }

  // SSH 连接管理
  Future<bool> connectSSH(SSHConfig config) async {
    try {
      _isLoading = true;
      notifyListeners();

      final success = await _sshService.connect(config);
      if (success) {
        _activeSSHConfig = config;
        _isSSHConnected = true;
        
        // ✅ 关键修复：SSH连接成功后，自动切换到SSH模式
        if (_isLocalMode) {
          debugPrint('🔄 SSH连接成功，自动切换到SSH远程模式');
          _isLocalMode = false;
        }
        
        _currentPath = config.initialPath ?? '/';
        
        // ✅ 关键修复：先重置loading状态，再加载目录（避免被防重复逻辑拦截）
        _isLoading = false;
        notifyListeners();
        await _loadCurrentDirectory();
      } else {
        _isLoading = false;
        notifyListeners();
      }
      return success;
    } catch (e) {
      debugPrint('SSH 连接失败: $e');
      _isLoading = false;
      notifyListeners();
      return false;
    }
  }

  Future<void> disconnectSSH() async {
    await _sshService.disconnect();
    _activeSSHConfig = null;
    _isSSHConnected = false;
    
    // 如果当前不是本地模式，则清空文件列表
    if (!_isLocalMode) {
      _currentFiles.clear();
      _currentPath = '/';
    }
    
    notifyListeners();
  }

  /// ✅ 公开方法：手动触发网络恢复检查（供main.dart调用）
  Future<void> handleNetworkReconnected() async {
    debugPrint('🔄 手动触发网络恢复检查...');
    
    // ✅ 关键修复：本地模式下完全不受网络影响，直接返回
    if (_isLocalMode) {
      debugPrint('ℹ️ 本地模式，网络恢复不影响播放，跳过检查');
      return;
    }
    
    // ✅ 关键修复：先检查SSH是否已经连接
    final wasConnected = _sshService.isConnected;
    if (wasConnected) {
      debugPrint('ℹ️ SSH已连接，无需重连');
      // 仍有待恢复的播放请求时，直接执行自动续播
      if (_needResumeOnReconnect) {
        debugPrint('🔄 仍有待恢复的播放请求，执行自动续播');
        await _resumePlaybackAfterReconnect();
      }
      return;
    }
    
    // ✅ 关键修复：如果用户主动暂停，不进行自动恢复
    if (_userManuallyPaused) {
      debugPrint('⚠️ 用户已主动暂停，网络恢复后不自动恢复播放');
      _needResumeOnReconnect = false;
      return;
    }
    
    // ✅ 关键改进：增加重试机制，应对VPN刚恢复时网络不稳定的情况
    int retryCount = 0;
    const maxRetries = 3;
    bool success = false;
    
    while (retryCount < maxRetries && !success) {
      if (retryCount > 0) {
        final delaySeconds = 3 * retryCount; // 第1次等3秒，第2次等6秒
        debugPrint('⏳ 等待$delaySeconds秒后重试SSH重连（${retryCount + 1}/$maxRetries）...');
        await Future.delayed(Duration(seconds: delaySeconds));
      }
      
      debugPrint('🔄 SSH重连尝试 (${retryCount + 1}/$maxRetries)...');
      success = await _sshService.checkAndReconnectIfNeeded();
      
      if (!success) {
        retryCount++;
        debugPrint('❌ SSH重连失败（尝试 $retryCount/$maxRetries）');
      }
    }
    
    if (success) {
      debugPrint('✅ SSH重连成功，准备恢复播放');
      _isSSHConnected = true;
      notifyListeners();
      
      // 延迟一下确保连接稳定
      await Future.delayed(const Duration(milliseconds: 500));
      
      // 恢复播放
      await _resumePlaybackAfterReconnect();
    } else {
      debugPrint('⚠️ SSH重连失败（已尝试 $maxRetries 次），将由SSH心跳检测继续重试');
      _isSSHConnected = false;
      notifyListeners();
    }
  }

  /// ✅ 切换到本地文件模式
  Future<bool> switchToLocalMode() async {
    if (_isLocalMode) return true;
    
    debugPrint('🔄 切换到本地文件模式');
    
    // ✅ 请求存储权限
    final hasPermission = await _permissionService.ensureStoragePermission();
    if (!hasPermission) {
      debugPrint('❌ 存储权限被拒绝，无法切换到本地模式');
      return false;
    }
    
    _isLocalMode = true;
    
    // ✅ 设置默认可访问的公共目录
    // 优先级：Download > Music > 应用专属目录
    try {
      // 首先尝试常用的公共目录
      final downloadDir = Directory('/storage/emulated/0/Download');
      final musicDir = Directory('/storage/emulated/0/Music');
      
      if (await downloadDir.exists()) {
        _currentPath = '/storage/emulated/0/Download';
        debugPrint('✅ 使用Download目录: $_currentPath');
      } else if (await musicDir.exists()) {
        _currentPath = '/storage/emulated/0/Music';
        debugPrint('✅ 使用Music目录: $_currentPath');
      } else {
        // 回退到内部存储根目录
        _currentPath = '/storage/emulated/0';
        debugPrint('⚠️ 使用内部存储根目录: $_currentPath');
      }
    } catch (e) {
      debugPrint('⚠️ 检查目录失败: $e，使用默认路径');
      _currentPath = '/storage/emulated/0';
    }
    
    await _loadCurrentDirectory();
    notifyListeners();
    return true;
  }
  
  /// ✅ 切换到SSH远程模式
  Future<void> switchToSSHMode() async {
    if (!_isLocalMode) return;
    
    debugPrint('🔄 切换到SSH远程模式');
    _isLocalMode = false;
    
    // ✅ 修复：根据SSH配置设置初始路径
    if (_activeSSHConfig != null) {
      _currentPath = _activeSSHConfig!.initialPath ?? '/';
      debugPrint('📍 使用SSH配置的初始路径: $_currentPath');
    } else {
      _currentPath = '/';
      debugPrint('📍 无SSH配置，使用根目录');
    }
    
    // 如果SSH已连接，加载当前目录
    if (_isSSHConnected) {
      await _loadCurrentDirectory();
    } else {
      _currentFiles.clear();
      debugPrint('⚠️ SSH未连接，显示空列表');
    }
    
    notifyListeners();
  }

  /// ✅ 新增：强制刷新当前目录（用于Tab切换时）
  Future<void> forceRefreshCurrentDirectory() async {
    debugPrint('🔄 强制刷新当前目录: $_currentPath (本地模式: $_isLocalMode, SSH连接: $_isSSHConnected)');

    // 增加刷新计数器，触发UI重新构建
    _refreshCounter++;

    // ✅ 真正重新加载目录（不再先无条件 resetLoading，避免打断正常加载）
    await _loadCurrentDirectory();
  }

  // 文件浏览
  Future<void> _loadCurrentDirectory() async {
    // 如果是本地模式，不需要 SSH 连接
    if (!_isLocalMode && !_isSSHConnected) {
      debugPrint('⚠️ 未连接任何模式（本地/SSH），无法加载目录');
      return;
    }

    // ✅ 关键修复：用“加载令牌”替代“isLoading 就跳过”。
    // 旧实现下 navigateTo 已经改了路径，却因正在加载被直接丢弃，
    // 造成路径显示与文件列表不一致；现在并发加载只保留最新一轮结果。
    final token = ++_loadToken;

    try {
      _isLoading = true;
      notifyListeners();
      
      debugPrint('📂 开始加载目录: $_currentPath (本地模式: $_isLocalMode)');

      if (_isLocalMode) {
        // ✅ 本地文件模式加载逻辑
        debugPrint('📁 加载本地目录: $_currentPath');
        await Future.delayed(Duration.zero);
        
        try {
          final directory = Directory(_currentPath);
          
          if (!await directory.exists()) {
            debugPrint('❌ 目录不存在: $_currentPath');
            _currentFiles = [];
            
            // 尝试回退到根目录
            if (_currentPath != '/storage/emulated/0') {
              debugPrint('🔄 尝试回退到内部存储根目录...');
              _currentPath = '/storage/emulated/0';
              await _loadCurrentDirectory();
              return;
            }
            notifyListeners();
            return;
          }
          
          // 检查读取权限
          try {
            await directory.list().first.timeout(const Duration(seconds: 2));
          } catch (e) {
            debugPrint('❌ 无权限读取目录: $e');
            _currentFiles = [];
            notifyListeners();
            return;
          }
          
          // 列出所有文件和文件夹
          final entities = await directory.list().toList();
          if (token != _loadToken) return; // 已有更新的加载请求，丢弃本轮结果
          debugPrint('📊 找到 ${entities.length} 个项目');
          
          _currentFiles = entities.map((entity) {
            try {
              final stat = entity.statSync();
              final isDir = stat.type == FileSystemEntityType.directory;
              
              // ✅ 正确提取文件名：从完整路径中提取最后一部分
              final fileName = entity.path.split('/').lastWhere(
                (segment) => segment.isNotEmpty,
                orElse: () => entity.path,
              );
              
              debugPrint('📄 文件: path=${entity.path}, name=$fileName, isDir=$isDir');
              
              return MediaFile(
                path: entity.path,
                name: fileName,
                isDirectory: isDir,
                size: isDir ? null : stat.size,
                sourceType: FileSourceType.local, // ✅ 明确标识为本地文件
              );

            } catch (e) {
              debugPrint('⚠️ 跳过无法访问的项目: ${entity.path}, 错误: $e');
              // 返回一个占位对象或跳过
              return null;
            }
          }).whereType<MediaFile>().toList(); // 过滤掉null值
          
          debugPrint('✅ 成功加载 ${_currentFiles.length} 个有效项目');
          
        } catch (e, stackTrace) {
          debugPrint('❌ 加载本地目录失败: $e');
          debugPrint('📚 堆栈: $stackTrace');
          _currentFiles = [];
        }
      } else {
        // ✅ SSH 远程模式加载逻辑
        // 在加载目录前确保 SSH 连接有效
        final isConnected = await _ensureSSHConnection();
        if (!isConnected) {
          _isSSHConnected = false;
          _currentFiles = [];
          debugPrint('❌ SSH 连接失败，无法加载目录');
          return;
        }

        // ✅ 关键修复：将耗时的SSH操作放到后台执行，避免阻塞UI线程
        await Future.delayed(Duration.zero);
        
        final sshFiles = await _sshService.listDirectory(_currentPath);
        if (token != _loadToken) return; // 已有更新的加载请求，丢弃本轮结果

        // ✅ 关键修复：将SSH获取的文件标记为远程文件
        _currentFiles = sshFiles.map((file) => MediaFile(
          path: file.path,
          name: file.name,
          isDirectory: file.isDirectory,
          size: file.size,
          modified: file.modified,
          duration: file.duration,
          sourceType: FileSourceType.ssh, // ✅ 明确标识为SSH远程文件
        )).toList();
      }
      
      // ✅ 排序操作也可能耗时，让出控制权
      await Future.delayed(Duration.zero);
      
      // 排序：目录在前，文件在后
      _currentFiles.sort((a, b) {
        if (a.isDirectory && !b.isDirectory) return -1;
        if (!a.isDirectory && b.isDirectory) return 1;
        return a.name.compareTo(b.name);
      });
      
      debugPrint('✅ 目录加载完成，共 ${_currentFiles.length} 个项目');
    } catch (e) {
      debugPrint('❌ 加载目录失败: $e');
      _currentFiles = [];
    } finally {
      // ✅ 只有最新一轮加载才能结束 loading 状态，避免过期请求提前置空
      if (token == _loadToken) {
        _isLoading = false;
        notifyListeners();
        debugPrint('🏁 目录加载流程结束，isLoading=false');
      }
    }
  }

  Future<void> navigateTo(String path) async {
    _currentPath = path;
    await _loadCurrentDirectory();
  }

  Future<void> navigateToParent() async {
    if (_currentPath == '/' || _currentPath.isEmpty) {
      _currentPath = '/';
      return;
    }

    // 移除末尾的斜杠（如果有）
    String cleanPath = _currentPath.endsWith('/') 
        ? _currentPath.substring(0, _currentPath.length - 1) 
        : _currentPath;
    
    final parts = cleanPath.split('/');
    parts.removeLast();
    _currentPath = parts.isEmpty ? '/' : parts.join('/');
    await _loadCurrentDirectory();
  }

  // 播放控制
  Future<void> playMedia(MediaFile file, {bool syncPlaylistIndex = true}) async {
    debugPrint('🎬 ========== playMedia 开始 ==========');
    debugPrint('📄 文件: ${file.name}');
    debugPrint('📍 路径: ${file.path}');
    debugPrint('🎵 isMedia: ${file.isMedia}');
    debugPrint('📂 isAudio: ${file.isAudio}, isVideo: ${file.isVideo}');

    if (!file.isMedia) {
      debugPrint('❌ 文件不是媒体文件，跳过播放');
      return;
    }

    // ✅ 切歌前取消上一轮预缓存，避免继续为旧曲目占用带宽
    _stopPrecaching();

    // ✅ 关键修复：确保前台服务已启动（首次播放时）
    await _ensureForegroundServiceStarted();

    // ✅ 关键修复：播放新文件时清除"用户主动暂停"标志与待恢复标志，
    // 否则会被状态监听中的暂停保护逻辑立即打断（切歌后马上又变回暂停）
    _userManuallyPaused = false;
    _needResumeOnReconnect = false;
    _playbackPositionBeforeDisconnect = null;

    // 如果文件在播放列表中，同步 currentIndex（仅当 syncPlaylistIndex 为 true 时）
    if (syncPlaylistIndex) {
      final playlistIndex = _playlist.indexWhere((f) => f.path == file.path);
      if (playlistIndex >= 0) {
        debugPrint('🔗 文件在播放列表中，同步索引: $playlistIndex');
        _currentIndex = playlistIndex;
      }
    }

    debugPrint('▶️ playMedia 调用: 文件=${file.name}, 当前 _currentIndex=$_currentIndex, _playlist 长度=${_playlist.length}');

    try {
      _isLoading = true;
      _currentPlayingFile = file;
      // ✅ 新曲目：先清零位置/时长，避免蓝牙/车机沿用上一曲的进度与总长
      // （真实时长要等 just_audio 解析完文件头后通过 durationStream 补发）
      _position = Duration.zero;
      _duration = Duration.zero;
      _lastReportedMetadataDurationMs = 0;
      _lastMediaSessionPositionPush = DateTime.fromMillisecondsSinceEpoch(0);
      notifyListeners();

      // ✅ 更新 MediaSession 元数据（蓝牙设备显示曲目名称）
      _updateMediaSessionMetadata(file);

      // ✅ 关键修复：根据模式选择播放方式
      if (_isLocalMode) {
        // 本地文件模式：直接播放本地文件
        debugPrint('📁 本地模式：直接播放文件 ${file.path}');
        _isPlayingFromCache = false;
        await _audioPlayerService.playFile(file.path, isVideo: file.isVideo);
      } else {
        // SSH 远程模式：优先使用本地缓存，未命中再走流式播放
        final cachedPath = await _cacheService.getCachedPath(file.path);
        if (cachedPath != null) {
          debugPrint('💾 命中本地缓存，直接播放: $cachedPath');
          _isPlayingFromCache = true;
          await _audioPlayerService.playUrl(
            Uri.file(cachedPath).toString(),
            isVideo: file.isVideo,
          );
        } else {
          _isPlayingFromCache = false;
          debugPrint('🌐 SSH模式：启动 HTTP 流式服务...');
          await _playMediaStreaming(file);
        }
      }

      // 等待播放器就绪（解决首次播放无声问题）
      final isReady = await _waitForPlayerReady(timeout: const Duration(seconds: 15));
      
      if (isReady) {
        _isPlaying = true;
        debugPrint('✅ 播放完成设置: _currentIndex=$_currentIndex');
        
        // ✅ 更新播放状态为播放中
        _updateMediaSessionPlaybackState(isPlaying: true);
        
        // 播放稳定后启动预缓存（当前曲目 + 下一条），避免与首播抢占带宽
        _schedulePrecachingAfterPlayback(file);
      } else {
        debugPrint('⚠️ 播放器未就绪，尝试重新播放');
        await _audioPlayerService.play();
        final retryReady = await _waitForPlayerReady(timeout: const Duration(seconds: 5));
        _isPlaying = retryReady;
        
        // ✅ 更新播放状态
        _updateMediaSessionPlaybackState(isPlaying: retryReady);
      }
      
      // 保存播放位置
      await _saveCurrentPlaybackPosition();
    } catch (e, stackTrace) {
      debugPrint('❌ 播放失败: $e');
      debugPrint('📚 堆栈: $stackTrace');
      _isPlaying = false;
      
      // ✅ 播放失败时更新状态为暂停
      _updateMediaSessionPlaybackState(isPlaying: false);
    } finally {
      _isLoading = false;
      notifyListeners();
    }
  }

  // 大文件：真正的流式下载边下边播（现在所有文件都用这个方法）
  Future<void> _playMediaStreaming(MediaFile file) async {
    debugPrint('🌐 启动 HTTP 流式服务...');

    final fileSize = file.size ?? await _sshService.getFileSize(file.path) ?? 0;

    // 启动流式服务（使用独立的 SSH 连接）
    final streamUrl = await _streamingService.startStreaming(
      sshClient: _sshService.getClient(),
      remotePath: file.path,
      fileSize: fileSize,
      createNewSshClient: _sshService.createNewConnection,
    );

    debugPrint('🎵 开始播放流式媒体: $streamUrl');
    final isVideo = file.isVideo;
    await _audioPlayerService.playUrl(streamUrl, isVideo: isVideo);
  }

  /// 播放稳定后延迟启动预缓存，避免与首播抢占带宽
  void _schedulePrecachingAfterPlayback(MediaFile file) {
    if (_isLocalMode) return;
    Future.delayed(const Duration(seconds: 5), () {
      if (_currentPlayingFile?.path != file.path || !_isPlaying) return;
      unawaited(_startPrecaching());
    });
  }

  /// 启动预缓存：先缓存当前曲目，再缓存下一条曲目
  ///
  /// 目的：网络短暂中断时，当前曲目与下一条仍可继续播放。
  /// 下载任务串行执行，带宽不足时 AudioCacheService 会主动中止本轮缓存。
  Future<void> _startPrecaching() async {
    if (_isLocalMode) return;
    if (!_networkMonitor.isConnected) {
      debugPrint('⚠️ 当前无网络，跳过预缓存');
      return;
    }
    if (_isPrecaching) {
      debugPrint('ℹ️ 预缓存已在运行，跳过');
      return;
    }

    // 预缓存依赖 SSH 连接（从缓存播放时可能已断开）
    if (_sshService.getClient() == null) {
      final reconnected = await _sshService.checkAndReconnectIfNeeded();
      if (!reconnected) {
        debugPrint('⚠️ SSH 不可用，跳过预缓存');
        return;
      }
    }

    final targets = <MediaFile>[];
    final current = _currentPlayingFile;
    if (current != null && current.isSSHFile) targets.add(current);

    final nextIndex = _getNextIndex();
    if (nextIndex != null && nextIndex != _currentIndex) {
      final next = _playlist[nextIndex];
      if (next.isSSHFile && next.path != current?.path) targets.add(next);
    }
    if (targets.isEmpty) return;

    _isPrecaching = true;
    final token = ++_precacheToken;
    try {
      for (final file in targets) {
        if (token != _precacheToken) break; // 已被新一轮或停止操作作废
        if (_isLocalMode) break;
        if (!_networkMonitor.isConnected) {
          debugPrint('⚠️ 网络已断开，停止预缓存');
          break;
        }
        if (await _cacheService.hasCache(file.path)) {
          debugPrint('✅ 已有缓存，跳过: ${file.name}');
          continue;
        }
        debugPrint('⬇️ 预缓存: ${file.name}');
        final ok = await _cacheService.scheduleCache(file.path);
        if (!ok) {
          debugPrint('⚠️ 预缓存未完成（带宽不足/网络中断/任务取消），结束本轮');
          break;
        }
      }
    } finally {
      // 只有仍属当前轮次时才清除运行标志，避免误清新一轮的状态
      if (token == _precacheToken) {
        _isPrecaching = false;
        _cacheFileCount = _cacheService.fileCount;
        notifyListeners();
      }
    }
  }

  /// 停止预缓存并取消进行中的下载
  void _stopPrecaching() {
    _precacheToken++; // 作废进行中的轮次
    _isPrecaching = false;
    _cacheService.cancelAll();
  }

  /// 等待播放器就绪（解决首次播放无声问题）
  Future<bool> _waitForPlayerReady({Duration timeout = const Duration(seconds: 10)}) async {
    final startTime = DateTime.now();
    
    // ✅ 关键修复：优先使用 processingStateStream 监听（更可靠）
    try {
      final completer = Completer<bool>();
      StreamSubscription? subscription;
      
      subscription = _audioPlayerService.playbackStateStream.listen((state) {
        debugPrint('📊 等待就绪 - 当前状态: $state, isPlaying: ${_audioPlayerService.isPlaying}');
        
        // 当状态变为 playing 且位置有进展时，认为就绪
        if (state == PlayerState.playing && _audioPlayerService.currentPosition >= Duration.zero) {
          if (!completer.isCompleted) {
            debugPrint('✅ 播放器已就绪 (状态: $state, 位置: ${_audioPlayerService.currentPosition})');
            completer.complete(true);
          }
        }
      });
      
      // 设置超时
      final timer = Timer(timeout, () {
        if (!completer.isCompleted) {
          debugPrint('⚠️ 等待播放器就绪超时 (${timeout.inSeconds}秒)，尝试兜底检查');
          
          // 兜底：轮询检查
          subscription?.cancel();
          
          // 即使 position 为 0，只要 isPlaying 为 true 也认为成功
          if (_audioPlayerService.isPlaying) {
            debugPrint('✅ 兜底检查通过: isPlaying=true');
            completer.complete(true);
          } else {
            completer.complete(false);
          }
        }
      });
      
      final result = await completer.future;
      subscription.cancel();
      timer.cancel();
      return result;
    } catch (e) {
      debugPrint('⚠️ 监听播放状态失败: $e，使用兜底轮询');
      
      // 兜底方案：轮询检查
      while (DateTime.now().difference(startTime) < timeout) {
        // 直接检查播放器的实际状态
        if (_audioPlayerService.isPlaying) {
          debugPrint('✅ 播放器已就绪 (位置: ${_audioPlayerService.currentPosition})');
          return true;
        }
        
        // 短暂等待后再次检查
        await Future.delayed(const Duration(milliseconds: 200));
      }
      
      debugPrint('⚠️ 等待播放器就绪超时 (${timeout.inSeconds}秒)');
      return false;
    }
  }

  Future<void> togglePlayPause() async {
    try {
      // ✅ 关键修复：以"实际播放状态"为准判断方向，避免界面状态滞后时
      // 用户点播放键反而执行了暂停（这是"按播放键无法恢复"的典型表现）
      final actuallyPlaying = _isPlaying || _audioPlayerService.isPlaying;

      if (actuallyPlaying) {
        // ✅ 关键修复：暂停前先保存播放位置（防止长期暂停后断点丢失）
        await _saveCurrentPlaybackPosition();

        _userManuallyPaused = true;
        _needResumeOnReconnect = false;
        _systemInterrupted = false;
        debugPrint('⏸️ 用户主动暂停，_isPlaying = false, _userManuallyPaused = true');

        await _audioPlayerService.pause();
        _isPlaying = false;
        _position = _audioPlayerService.currentPosition;

        _updateMediaSessionPlaybackState(isPlaying: false);
        notifyListeners();
        return;
      }

      // ✅ 关键修复：用户主动播放前，先清除暂停标志
      _userManuallyPaused = false;
      _systemInterrupted = false;
      debugPrint('▶️ 用户准备播放，已清除 _userManuallyPaused 标志');

      await _resumePlayback();
    } catch (e, stackTrace) {
      // ✅ 关键修复：不再向上抛出异常，避免 UI 卡死在错误状态
      debugPrint('❌ togglePlayPause 失败: $e');
      debugPrint('📚 堆栈: $stackTrace');
      _isPlaying = false;
      _updateMediaSessionPlaybackState(isPlaying: false);
      notifyListeners();
    }
  }

  /// ✅ 通知栏 / 蓝牙 / 耳机按键的"播放"命令：明确执行恢复播放
  Future<void> resumeFromControl() async {
    debugPrint('▶️ [媒体控制] 恢复播放');
    _userManuallyPaused = false;
    await _resumePlayback();
  }

  /// ✅ 通知栏 / 蓝牙 / 耳机按键的"暂停"命令：明确执行暂停
  Future<void> pauseFromControl() async {
    debugPrint('⏸️ [媒体控制] 暂停播放');
    if (_isPlaying || _audioPlayerService.isPlaying) {
      await togglePlayPause();
    } else {
      _isPlaying = false;
      _updateMediaSessionPlaybackState(isPlaying: false);
      notifyListeners();
    }
  }

  /// ✅ 恢复当前文件的播放（UI 播放键、通知栏、蓝牙按键统一入口）
  ///
  /// 与旧实现的区别：不再假设"流式服务一定还在运行"。
  /// 来电/断网等打断后流式服务可能已经停止，或本地 HTTP 音频流已经失效，
  /// 这时必须先重建音频流，否则 just_audio 无论如何都播不出声音。
  Future<void> _resumePlayback() async {
    final file = _currentPlayingFile;
    if (file == null) {
      debugPrint('⚠️ 没有正在播放的文件，忽略播放请求');
      return;
    }

    // 记录恢复起点：优先使用播放器真实位置，回退到 UI 记录的位置
    final playerPosition = _audioPlayerService.currentPosition;
    final resumePosition =
        playerPosition > Duration.zero ? playerPosition : _position;

    debugPrint('▶️ 准备恢复播放: ${file.name}, 起点: $resumePosition, '
        '流式服务运行中=${_streamingService.isRunning}, 本地模式=$_isLocalMode');

    if (_isLocalMode) {
      // 本地文件：直接恢复
      await _audioPlayerService.play();
      _isPlaying = true;
    } else if (_isPlayingFromCache) {
      // ✅ 当前播放源是本地缓存：网络是否可用都不影响恢复
      final resumed = await _audioPlayerService.resumeAndVerify();
      if (resumed) {
        _isPlaying = true;
      } else {
        debugPrint('⚠️ 缓存播放源无法恢复，重新加载缓存...');
        _isPlaying = await _restartStreamingPlayback(file, resumePosition);
      }
    } else if (_streamingService.isRunning) {
      // ✅ 来电/暂停等打断：音频流仍然有效，优先直接恢复
      final resumed = await _audioPlayerService.resumeAndVerify();
      if (resumed) {
        _isPlaying = true;
      } else {
        debugPrint('⚠️ 现有音频流无法恢复，重建流式播放...');
        _isPlaying = await _restartStreamingPlayback(file, resumePosition);
      }
    } else {
      // ✅ 流式服务已停止（断网/断流后被打断），必须重建流式服务
      debugPrint('⚠️ 流式服务未运行，重建流式播放...');
      _isPlaying = await _restartStreamingPlayback(file, resumePosition);
    }

    if (_isPlaying) {
      // 手动恢复成功，清除所有待恢复标志
      _needResumeOnReconnect = false;
      _playbackPositionBeforeDisconnect = null;
      _updateMediaSessionPlaybackState(isPlaying: true);
      debugPrint('✅ 恢复播放成功');
    } else {
      _isPlaying = false;
      _updateMediaSessionPlaybackState(isPlaying: false);
      debugPrint('❌ 恢复播放失败，保持暂停状态');
    }

    notifyListeners();
  }

  /// ✅ 重建播放并在 [restorePosition] 处恢复
  ///
  /// 优先级：本地缓存 > SSH 流式重建。
  /// 网络中断时缓存可直接恢复，无需等待 SSH 重连。
  Future<bool> _restartStreamingPlayback(
    MediaFile file,
    Duration restorePosition,
  ) async {
    debugPrint('🔄 重建播放: ${file.name}, 恢复位置: $restorePosition');

    // 1. 优先使用本地缓存（网络中断时也能立即恢复）
    final cachedPath = await _cacheService.getCachedPath(file.path);
    if (cachedPath != null) {
      debugPrint('💾 命中缓存，使用本地副本恢复: $cachedPath');
      _isPlayingFromCache = true;
      if (await _loadAndResume(
        Uri.file(cachedPath).toString(),
        file,
        restorePosition,
      )) {
        return true;
      }
      debugPrint('⚠️ 缓存恢复失败，回退到 SSH 流式重建');
    }

    // 2. 确保 SSH 连接可用（内部已做超时与异常保护）
    final sshReady = await _ensureSSHConnection();
    if (!sshReady) {
      debugPrint('❌ SSH 连接不可用，且无可用缓存，无法恢复播放');
      return false;
    }

    try {
      // 3. 先完全停止旧的流式服务，避免端口/连接冲突
      await _streamingService.stop();
      await Future.delayed(const Duration(milliseconds: 300));

      // 4. 重新启动流式服务
      final fileSize =
          file.size ?? await _sshService.getFileSize(file.path) ?? 0;
      final streamUrl = await _streamingService.startStreaming(
        sshClient: _sshService.getClient(),
        remotePath: file.path,
        fileSize: fileSize,
        createNewSshClient: _sshService.createNewConnection,
      );
      debugPrint('🎵 新的流式地址: $streamUrl');
      _isPlayingFromCache = false;

      return _loadAndResume(streamUrl, file, restorePosition);
    } catch (e, stackTrace) {
      debugPrint('❌ 重建流式播放异常: $e');
      debugPrint('📚 堆栈: $stackTrace');
      return false;
    }
  }

  /// 加载 [url]（本地缓存或 HTTP 流）、等待就绪、seek 到断点并校验播放
  Future<bool> _loadAndResume(
    String url,
    MediaFile file,
    Duration restorePosition,
  ) async {
    try {
      // 1. 加载数据源但不自动播放
      await _audioPlayerService.setUrlWithoutPlay(url, isVideo: file.isVideo);

      // 2. 等待播放器解析出时长（说明数据源已就绪）
      var waited = 0;
      const checkInterval = 100;
      const maxWait = 8000;
      while (waited < maxWait) {
        if (_audioPlayerService.duration > Duration.zero) break;
        await Future.delayed(const Duration(milliseconds: checkInterval));
        waited += checkInterval;
      }
      if (waited >= maxWait) {
        debugPrint('⚠️ 等待播放器就绪超时，仍然尝试 seek + 播放');
      }

      // 3. seek 到断点
      if (restorePosition > Duration.zero) {
        await _audioPlayerService.seek(restorePosition);
        await Future.delayed(const Duration(milliseconds: 300));
      }

      // 4. 真正开始播放并校验
      final resumed = await _audioPlayerService.resumeAndVerify(
        timeout: const Duration(seconds: 8),
      );
      debugPrint(resumed ? '✅ 播放已恢复' : '❌ 播放恢复失败');
      return resumed;
    } catch (e, stackTrace) {
      debugPrint('❌ 加载并恢复播放异常: $e');
      debugPrint('📚 堆栈: $stackTrace');
      return false;
    }
  }

  Future<void> seekTo(Duration position) async {
    await _audioPlayerService.seek(position);
    _position = position;
    // ✅ 拖动后立即回推播放状态，否则蓝牙/车机的进度条会回弹
    _updateMediaSessionPlaybackState(isPlaying: _isPlaying);
    notifyListeners();
  }

  /// ✅ 车机 / 通知栏拖动手柄回调（位置单位：毫秒）
  Future<void> seekFromControl(int positionMs) async {
    debugPrint('⏩ [媒体控制] 拖动到 ${positionMs}ms');
    await seekTo(Duration(milliseconds: positionMs));
  }

  /// ✅ 系统强制暂停（不设置用户主动暂停标志）
  ///
  /// [allowAutoResume] 为 true 时（来电、焦点暂时丢失）打断结束后自动续播；
  /// 为 false 时（其他应用永久抢走焦点）保持暂停，避免与其他应用争抢音频输出。
  Future<void> pauseBySystem({bool allowAutoResume = true}) async {
    try {
      final actuallyPlaying =
          _isPlaying || _audioPlayerService.isPlaying;
      if (!actuallyPlaying) {
        debugPrint('ℹ️ 系统强制暂停：当前已暂停，忽略');
        return;
      }

      // 记录被打断时的位置，便于恢复时续播
      _position = _audioPlayerService.currentPosition;
      await _audioPlayerService.pause();
      _isPlaying = false;
      _systemInterrupted = allowAutoResume;
      debugPrint('⏸️ 系统强制暂停（allowAutoResume=$allowAutoResume），位置: $_position, '
          '_userManuallyPaused 保持不变($_userManuallyPaused)');

      _updateMediaSessionPlaybackState(isPlaying: false);
      notifyListeners();
    } catch (e) {
      debugPrint('❌ 系统强制暂停失败: $e');
    }
  }

  Future<void> seekForward(Duration duration) async {
    await _audioPlayerService.seekForward(duration);
  }

  Future<void> seekBackward(Duration duration) async {
    await _audioPlayerService.seekBackward(duration);
  }

  // 播放列表管理
  Future<void> addToPlaylist(MediaFile file) async {
    if (!file.isMedia) return;
    // ✅ 去重：同一路径重复加入会让“下一首”重复播同一文件
    if (_playlist.any((item) => item.path == file.path)) {
      debugPrint('ℹ️ 已在播放列表中，忽略重复添加: ${file.path}');
      return;
    }
    _playlist.add(file);
    notifyListeners();
  }

  Future<void> addDirectoryToPlaylist(String path) async {
    // ✅ 修复：支持本地模式和SSH模式
    if (!_isLocalMode && !_isSSHConnected) {
      debugPrint('❌ 未连接到SSH服务器且不在本地模式');
      return;
    }

    try {
      _isLoading = true;
      notifyListeners();

      List<MediaFile> files;
      
      if (_isLocalMode) {
        // ✅ 本地模式：使用Dart Directory API
        debugPrint('📁 本地模式：扫描目录 $path');
        await Future.delayed(Duration.zero);
        
        final directory = Directory(path);
        if (!await directory.exists()) {
          debugPrint('❌ 目录不存在: $path');
          _isLoading = false;
          notifyListeners();
          return;
        }
        
        final entities = await directory.list().toList();
        files = entities.map((entity) {
          try {
            final stat = entity.statSync();
            final isDir = stat.type == FileSystemEntityType.directory;
            final fileName = entity.path.split('/').lastWhere(
              (segment) => segment.isNotEmpty,
              orElse: () => entity.path,
            );
            
            return MediaFile(
              path: entity.path,
              name: fileName,
              isDirectory: isDir,
              size: isDir ? null : stat.size,
              sourceType: FileSourceType.local, // ✅ 明确标识为本地文件
            );
          } catch (e) {
            debugPrint('⚠️ 跳过无法访问的项目: ${entity.path}');
            return null;
          }
        }).whereType<MediaFile>().toList();
        
        debugPrint('📊 本地目录扫描完成，找到 ${files.length} 个项目');
      } else {
        // ✅ SSH模式：使用SSH服务
        debugPrint('🌐 SSH模式：扫描目录 $path');
        await Future.delayed(Duration.zero);
        files = await _sshService.listDirectory(path);
        
        // ✅ 关键修复：将SSH获取的文件标记为远程文件
        files = files.map((file) => MediaFile(
          path: file.path,
          name: file.name,
          isDirectory: file.isDirectory,
          size: file.size,
          modified: file.modified,
          duration: file.duration,
          sourceType: FileSourceType.ssh, // ✅ 明确标识为SSH远程文件
        )).toList();
      }
      
      final mediaFiles = files.where((f) => f.isMedia).toList();
      mediaFiles.sort((a, b) => a.name.compareTo(b.name));
      
      debugPrint('🎵 发现 ${mediaFiles.length} 个媒体文件');
      
      // ✅ 分批添加到播放列表，每次添加后让出控制权给UI线程
      const batchSize = 50; // 每批处理50个文件
      for (int i = 0; i < mediaFiles.length; i += batchSize) {
        final end = (i + batchSize < mediaFiles.length) ? i + batchSize : mediaFiles.length;
        final batch = mediaFiles.sublist(i, end);
        _playlist.addAll(batch);
        
        // 让出控制权给UI线程，保持界面响应
        await Future.delayed(Duration.zero);
        notifyListeners();
        
        debugPrint('📋 已添加 $end/${mediaFiles.length} 个文件到播放列表');
      }
      
      debugPrint('✅ 播放列表添加完成，共 ${mediaFiles.length} 个文件');
    } catch (e, stackTrace) {
      debugPrint('❌ 添加目录到播放列表失败: $e');
      debugPrint('📚 堆栈: $stackTrace');
    } finally {
      _isLoading = false;
      notifyListeners();
    }
  }

  Future<void> playNextInPlaylist() async {
    if (_playlist.isEmpty) return;
    
    final nextIndex = _getNextIndex();
    if (nextIndex != null) {
      _currentIndex = nextIndex;
      debugPrint('⏭️ 下一曲: 索引 $_currentIndex, 文件 ${_playlist[_currentIndex].name}');
      await playMedia(_playlist[_currentIndex]);
    } else {
      debugPrint('⏹️ 播放列表结束（正常模式）');
    }
  }

  Future<void> playPreviousInPlaylist() async {
    if (_playlist.isEmpty) return;
    
    final prevIndex = _getPreviousIndex();
    if (prevIndex != null) {
      _currentIndex = prevIndex;
      debugPrint('⏮️ 上一曲: 索引 $_currentIndex, 文件 ${_playlist[_currentIndex].name}');
      await playMedia(_playlist[_currentIndex]);
    } else {
      debugPrint('⚠️ 已经是第一首歌曲');
    }
  }

  /// 从播放列表指定索引开始播放
  Future<void> playFromPlaylistIndex(int index) async {
    if (index >= 0 && index < _playlist.length) {
      debugPrint('🎵 从播放列表索引 $index 开始播放: ${_playlist[index].name}');
      _currentIndex = index;
      await playMedia(_playlist[_currentIndex]);
    } else {
      debugPrint('⚠️ 无效的播放列表索引: $index (列表长度: ${_playlist.length})');
    }
  }

  void clearPlaylist() {
    _playlist.clear();
    _currentIndex = 0;
    _shuffleIndices.clear(); // ✅ 清空随机索引
    _stopPrecaching();

    // ✅ 关键修复：清空列表时若正在播放，必须同时停止播放并清理当前曲目，
    // 否则会出现“列表为空却仍在播放 / 点下一首无效”的幽灵状态。
    if (_isPlaying || _currentPlayingFile != null) {
      _isPlaying = false;
      _currentPlayingFile = null;
      _isPlayingFromCache = false;
      unawaited(stopPlayback());
    }

    notifyListeners();
  }

  /// ✅ 切换播放模式：off -> all -> one -> shuffle -> off
  void toggleRepeatMode() {
    switch (_repeatMode) {
      case PlaylistRepeatMode.off:
        _repeatMode = PlaylistRepeatMode.all;
        debugPrint('🔁 切换到列表循环模式');
        break;
      case PlaylistRepeatMode.all:
        _repeatMode = PlaylistRepeatMode.one;
        debugPrint('🔂 切换到单曲循环模式');
        break;
      case PlaylistRepeatMode.one:
        _repeatMode = PlaylistRepeatMode.shuffle;
        _generateShuffleIndices();
        debugPrint('🔀 切换到随机播放模式');
        break;
      case PlaylistRepeatMode.shuffle:
        _repeatMode = PlaylistRepeatMode.off;
        _shuffleIndices.clear();
        debugPrint('➡️ 切换到正常播放模式');
        break;
    }
    notifyListeners();
  }

  /// ✅ 生成随机播放索引列表（Fisher-Yates洗牌算法）
  void _generateShuffleIndices() {
    if (_playlist.isEmpty) return;
    
    _shuffleIndices = List.generate(_playlist.length, (index) => index);
    
    final random = Random();
    for (int i = _shuffleIndices.length - 1; i > 0; i--) {
      final j = random.nextInt(i + 1);
      final temp = _shuffleIndices[i];
      _shuffleIndices[i] = _shuffleIndices[j];
      _shuffleIndices[j] = temp;
    }
    
    debugPrint('🔀 生成随机播放顺序: $_shuffleIndices');
  }

  /// ✅ 获取下一个播放索引（考虑播放模式）
  int? _getNextIndex() {
    if (_playlist.isEmpty) return null;
    
    switch (_repeatMode) {
      case PlaylistRepeatMode.off:
        return _currentIndex < _playlist.length - 1 ? _currentIndex + 1 : null;
        
      case PlaylistRepeatMode.all:
        return (_currentIndex + 1) % _playlist.length;
        
      case PlaylistRepeatMode.one:
        return _currentIndex;
        
      case PlaylistRepeatMode.shuffle:
        if (_shuffleIndices.isEmpty) {
          _generateShuffleIndices();
        }
        
        final currentShufflePos = _shuffleIndices.indexOf(_currentIndex);
        if (currentShufflePos >= 0 && currentShufflePos < _shuffleIndices.length - 1) {
          return _shuffleIndices[currentShufflePos + 1];
        } else {
          _generateShuffleIndices();
          return _shuffleIndices.isNotEmpty ? _shuffleIndices[0] : null;
        }
    }
  }

  /// ✅ 获取上一个播放索引（考虑播放模式）
  int? _getPreviousIndex() {
    if (_playlist.isEmpty) return null;
    
    switch (_repeatMode) {
      case PlaylistRepeatMode.off:
      case PlaylistRepeatMode.all:
      case PlaylistRepeatMode.one:
        return _currentIndex > 0 ? _currentIndex - 1 : null;
        
      case PlaylistRepeatMode.shuffle:
        if (_shuffleIndices.isEmpty) {
          _generateShuffleIndices();
        }
        
        final currentShufflePos = _shuffleIndices.indexOf(_currentIndex);
        if (currentShufflePos > 0) {
          return _shuffleIndices[currentShufflePos - 1];
        } else {
          return null;
        }
    }
  }

  void removeFromPlaylist(int index) {
    if (index < 0 || index >= _playlist.length) return;

    _playlist.removeAt(index);

    // ✅ 关键修复：删除当前曲之前的项时同步左移索引，
    // 否则 _currentIndex 会指向错误的曲目（下一首/上一首错位）
    if (index < _currentIndex) {
      _currentIndex--;
    } else if (index == _currentIndex) {
      if (_playlist.isEmpty) {
        _currentIndex = 0;
        _currentPlayingFile = null;
        _isPlaying = false;
        unawaited(stopPlayback());
      } else if (_currentIndex >= _playlist.length) {
        // 删除的是最后一首：索引落到新的末位，当前曲继续播完
        _currentIndex = _playlist.length - 1;
      }
    }

    notifyListeners();
  }

  /// 重排播放列表（拖拽排序）
  void reorderPlaylist(int oldIndex, int newIndex) {
    if (oldIndex < 0 || oldIndex >= _playlist.length || 
        newIndex < 0 || newIndex >= _playlist.length) {
      return;
    }

    // 保存当前播放的文件
    final wasPlayingCurrent = _currentIndex == oldIndex;
    
    // 移动项目
    final item = _playlist.removeAt(oldIndex);
    _playlist.insert(newIndex, item);
    
    // 更新当前播放索引
    if (wasPlayingCurrent) {
      _currentIndex = newIndex;
    } else {
      // 如果移动的项目在当前播放项之前，需要调整索引
      if (oldIndex < _currentIndex && newIndex >= _currentIndex) {
        _currentIndex--;
      } else if (oldIndex > _currentIndex && newIndex <= _currentIndex) {
        _currentIndex++;
      }
    }
    
    notifyListeners();
    debugPrint('🔄 播放列表重排: $oldIndex -> $newIndex');
  }

  /// 清除音频缓存（含当前/下一条曲目的预缓存文件与历史临时文件）
  Future<void> clearDownloadCache() async {
    debugPrint('🗑️ 开始清除下载缓存...');
    _stopPrecaching();

    int deletedCount = 0;
    int totalSize = 0;

    // 1. 清除音频缓存目录（预缓存的整曲文件）
    try {
      final cacheCount = _cacheService.fileCount;
      final cacheSize = await _cacheService.getTotalSize();
      await _cacheService.clear();
      deletedCount += cacheCount;
      totalSize += cacheSize;
      _cacheFileCount = 0;
      debugPrint('  💾 已清除音频缓存: $cacheCount 个文件 (${_formatFileSize(cacheSize)})');
    } catch (e) {
      debugPrint('⚠️ 清除音频缓存失败: $e');
    }
    
    // 2. ✅ 关键修复：清除临时目录中的所有历史文件
    try {
      final tempDir = await getTemporaryDirectory();
      debugPrint('📁 扫描临时目录: ${tempDir.path}');
      
      final entities = await tempDir.list().toList();
      
      for (final entity in entities) {
        if (entity is File) {
          // 只删除我们的临时文件（以 temp_ 开头或 .mp3/.mp4/.wav 等音频扩展名）
          final fileName = entity.uri.pathSegments.last;
          if (fileName.startsWith('temp_') || 
              fileName.endsWith('.mp3') || 
              fileName.endsWith('.mp4') || 
              fileName.endsWith('.wav') ||
              fileName.endsWith('.flac') ||
              fileName.endsWith('.aac') ||
              fileName.endsWith('.m4a')) {
            try {
              final fileSize = await entity.length();
              totalSize += fileSize;
              await entity.delete();
              deletedCount++;
              debugPrint('  📄 删除历史文件: $fileName (${_formatFileSize(fileSize)})');
            } catch (e) {
              debugPrint('⚠️ 删除历史文件失败: $e');
            }
          }
        } else if (entity is Directory) {
          // 递归删除子目录中的文件
          try {
            final subEntities = await entity.list().toList();
            for (final subEntity in subEntities) {
              if (subEntity is File) {
                final fileName = subEntity.uri.pathSegments.last;
                if (fileName.startsWith('temp_') || 
                    fileName.endsWith('.mp3') || 
                    fileName.endsWith('.mp4') || 
                    fileName.endsWith('.wav') ||
                    fileName.endsWith('.flac') ||
                    fileName.endsWith('.aac') ||
                    fileName.endsWith('.m4a')) {
                  final fileSize = await subEntity.length();
                  totalSize += fileSize;
                  await subEntity.delete();
                  deletedCount++;
                  debugPrint('  📄 删除子目录文件: $fileName (${_formatFileSize(fileSize)})');
                }
              }
            }
          } catch (e) {
            debugPrint('⚠️ 扫描子目录失败: $e');
          }
        }
      }
    } catch (e) {
      debugPrint('⚠️ 扫描临时目录失败: $e');
    }
    
    // 3. ✅ 扫描应用缓存目录（递归），只清理音频/临时文件。
    // 旧实现删除 cacheDir 下所有文件，会连带清掉其它插件（通知图片、
    // HTTP 缓存等）的数据，属于过度清理。
    try {
      final cacheDir = await getApplicationCacheDirectory();
      debugPrint('📁 扫描应用缓存目录: ${cacheDir.path}');
      
      if (await cacheDir.exists()) {
        final entities = await cacheDir.list(recursive: true).toList();
        
        for (final entity in entities) {
          if (entity is! File) continue;
          final fileName = entity.uri.pathSegments.last;
          final isAudioOrTemp = fileName.startsWith('temp_') ||
              fileName.startsWith('cache_') ||
              fileName.endsWith('.tmp') ||
              fileName.endsWith('.mp3') ||
              fileName.endsWith('.mp4') ||
              fileName.endsWith('.wav') ||
              fileName.endsWith('.flac') ||
              fileName.endsWith('.aac') ||
              fileName.endsWith('.m4a');
          if (!isAudioOrTemp) continue;
          
          try {
            final fileSize = await entity.length();
            totalSize += fileSize;
            await entity.delete();
            deletedCount++;
            debugPrint('  📄 删除缓存目录文件: ${entity.path} (${_formatFileSize(fileSize)})');
          } catch (e) {
            debugPrint('⚠️ 删除缓存目录文件失败: $e');
          }
        }
      }
    } catch (e) {
      debugPrint('⚠️ 扫描应用缓存目录失败: $e');
    }
    
    // 4. ✅ 新增：清除应用支持目录中的临时文件（可选，谨慎使用）
    try {
      final appSupportDir = await getApplicationSupportDirectory();
      debugPrint('📁 扫描应用支持目录: ${appSupportDir.path}');
      
      if (await appSupportDir.exists()) {
        // 只删除明确的临时文件，避免误删重要数据
        final entities = await appSupportDir.list(recursive: true).toList();
        
        for (final entity in entities) {
          if (entity is File) {
            final fileName = entity.uri.pathSegments.last;
            // 只删除明显的临时文件
            if (fileName.startsWith('temp_') || 
                fileName.startsWith('cache_') ||
                fileName.endsWith('.tmp')) {
              try {
                final fileSize = await entity.length();
                totalSize += fileSize;
                await entity.delete();
                deletedCount++;
                debugPrint('  📄 删除支持目录临时文件: $fileName (${_formatFileSize(fileSize)})');
              } catch (e) {
                debugPrint('⚠️ 删除支持目录文件失败: $e');
              }
            }
          }
        }
      }
    } catch (e) {
      debugPrint('⚠️ 扫描应用支持目录失败: $e');
    }
    
    // 5. ✅ 新增：清除应用缓存目录中的临时文件（谨慎操作，避免删除系统文件）
    try {
      final cacheDir = await getApplicationCacheDirectory();
      debugPrint('📁 扫描应用缓存目录: ${cacheDir.path}');
      
      if (await cacheDir.exists()) {
        // 只删除明显的临时文件，避免误删系统文件
        final entities = await cacheDir.list(recursive: false).toList();
        
        for (final entity in entities) {
          if (entity is File) {
            final fileName = entity.uri.pathSegments.last;
            // 只删除我们的临时文件模式
            if (fileName.startsWith('temp_') || 
                fileName.startsWith('cache_') ||
                fileName.endsWith('.tmp') ||
                fileName.endsWith('.mp3') ||
                fileName.endsWith('.mp4') ||
                fileName.endsWith('.wav') ||
                fileName.endsWith('.flac') ||
                fileName.endsWith('.aac') ||
                fileName.endsWith('.m4a')) {
              try {
                final fileSize = await entity.length();
                totalSize += fileSize;
                await entity.delete();
                deletedCount++;
                debugPrint('  📄 删除缓存目录文件: $fileName (${_formatFileSize(fileSize)})');
              } catch (e) {
                debugPrint('⚠️ 删除缓存目录文件失败: $e');
              }
            }
          } else if (entity is Directory) {
            // 递归删除子目录中的临时文件
            try {
              final subEntities = await entity.list(recursive: true).toList();
              for (final subEntity in subEntities) {
                if (subEntity is File) {
                  final fileName = subEntity.uri.pathSegments.last;
                  if (fileName.startsWith('temp_') || 
                      fileName.startsWith('cache_') ||
                      fileName.endsWith('.tmp') ||
                      fileName.endsWith('.mp3') ||
                      fileName.endsWith('.mp4') ||
                      fileName.endsWith('.wav') ||
                      fileName.endsWith('.flac') ||
                      fileName.endsWith('.aac') ||
                      fileName.endsWith('.m4a')) {
                    try {
                      final fileSize = await subEntity.length();
                      totalSize += fileSize;
                      await subEntity.delete();
                      deletedCount++;
                      debugPrint('  📄 删除缓存子目录文件: $fileName (${_formatFileSize(fileSize)})');
                    } catch (e) {
                      debugPrint('⚠️ 删除缓存子目录文件失败: $e');
                    }
                  }
                }
              }
            } catch (e) {
              debugPrint('⚠️ 扫描缓存子目录失败: $e');
            }
          }
        }
      }
    } catch (e) {
      debugPrint('⚠️ 扫描应用缓存目录失败: $e');
    }
    
    // 6. ✅ 新增：扫描应用缓存目录中的临时文件
    try {
      final cacheDir = await getApplicationCacheDirectory();
      if (await cacheDir.exists()) {
        // 只扫描明显的临时文件，避免统计系统文件
        final entities = await cacheDir.list(recursive: false).toList();
        
        for (final entity in entities) {
          if (entity is File) {
            final fileName = entity.uri.pathSegments.last;
            // 匹配我们的临时文件模式
            if (fileName.startsWith('temp_') || 
                fileName.startsWith('cache_') ||
                fileName.endsWith('.tmp') ||
                fileName.endsWith('.mp3') ||
                fileName.endsWith('.mp4') ||
                fileName.endsWith('.wav') ||
                fileName.endsWith('.flac') ||
                fileName.endsWith('.aac') ||
                fileName.endsWith('.m4a')) {
              try {
                totalSize += await entity.length();
              } catch (e) {
                // 静默失败
              }
            }
          } else if (entity is Directory) {
            // 递归扫描子目录
            try {
              final subEntities = await entity.list(recursive: true).toList();
              for (final subEntity in subEntities) {
                if (subEntity is File) {
                  final fileName = subEntity.uri.pathSegments.last;
                  if (fileName.startsWith('temp_') || 
                      fileName.startsWith('cache_') ||
                      fileName.endsWith('.tmp') ||
                      fileName.endsWith('.mp3') ||
                      fileName.endsWith('.mp4') ||
                      fileName.endsWith('.wav') ||
                      fileName.endsWith('.flac') ||
                      fileName.endsWith('.aac') ||
                      fileName.endsWith('.m4a')) {
                    try {
                      totalSize += await subEntity.length();
                    } catch (e) {
                      // 静默失败
                    }
                  }
                }
              }
            } catch (e) {
              // 静默失败
            }
          }
        }
      }
    } catch (e) {
      debugPrint('⚠️ 扫描应用缓存目录失败: $e');
    }
    
    debugPrint('✅ 缓存清除完成: 删除 $deletedCount 个文件，释放 ${_formatFileSize(totalSize)} 空间');
    notifyListeners();
  }
  
  /// 格式化文件大小
  String _formatFileSize(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    if (bytes < 1024 * 1024 * 1024) return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
  }

  /// 获取缓存大小（音频预缓存 + 历史临时文件）
  Future<int> getCacheSize() async {
    int totalSize = 0;

    // 1. 音频预缓存目录
    try {
      totalSize += await _cacheService.getTotalSize();
    } catch (e) {
      debugPrint('⚠️ 统计音频缓存大小失败: $e');
    }
    
    // 2. ✅ 扫描临时目录中的所有历史文件
    try {
      final tempDir = await getTemporaryDirectory();
      final entities = await tempDir.list().toList();
      
      for (final entity in entities) {
        if (entity is File) {
          final fileName = entity.uri.pathSegments.last;
          // 匹配我们的临时文件模式
          if (fileName.startsWith('temp_') || 
              fileName.endsWith('.mp3') || 
              fileName.endsWith('.mp4') || 
              fileName.endsWith('.wav') ||
              fileName.endsWith('.flac') ||
              fileName.endsWith('.aac') ||
              fileName.endsWith('.m4a')) {
            try {
              totalSize += await entity.length();
            } catch (e) {
              // 静默失败
            }
          }
        } else if (entity is Directory) {
          // 递归扫描子目录
          try {
            final subEntities = await entity.list().toList();
            for (final subEntity in subEntities) {
              if (subEntity is File) {
                final fileName = subEntity.uri.pathSegments.last;
                if (fileName.startsWith('temp_') || 
                    fileName.endsWith('.mp3') || 
                    fileName.endsWith('.mp4') ||
                    fileName.endsWith('.wav') ||
                    fileName.endsWith('.flac') ||
                    fileName.endsWith('.aac') ||
                    fileName.endsWith('.m4a')) {
                  try {
                    totalSize += await subEntity.length();
                  } catch (e) {
                    // 静默失败
                  }
                }
              }
            }
          } catch (e) {
            // 静默失败
          }
        }
      }
    } catch (e) {
      debugPrint('⚠️ 扫描临时目录失败: $e');
    }
    
    // 3. ✅ 新增：扫描应用缓存目录
    try {
      final cacheDir = await getApplicationCacheDirectory();
      if (await cacheDir.exists()) {
        final entities = await cacheDir.list(recursive: true).toList();
        for (final entity in entities) {
          if (entity is File) {
            try {
              totalSize += await entity.length();
            } catch (e) {
              // 静默失败
            }
          }
        }
      }
    } catch (e) {
      debugPrint('⚠️ 扫描应用缓存目录失败: $e');
    }
    
    // 4. ✅ 新增：扫描应用支持目录中的临时文件
    try {
      final appSupportDir = await getApplicationSupportDirectory();
      if (await appSupportDir.exists()) {
        final entities = await appSupportDir.list(recursive: true).toList();
        for (final entity in entities) {
          if (entity is File) {
            final fileName = entity.uri.pathSegments.last;
            // 只统计明显的临时文件
            if (fileName.startsWith('temp_') || 
                fileName.startsWith('cache_') ||
                fileName.endsWith('.tmp')) {
              try {
                totalSize += await entity.length();
              } catch (e) {
                // 静默失败
              }
            }
          }
        }
      }
    } catch (e) {
      debugPrint('⚠️ 扫描应用支持目录失败: $e');
    }
    
    return totalSize;
  }

  /// 获取缓存文件数量
  int get cacheFileCount => _cacheFileCount;

  /// ✅ 公开方法：保存当前播放位置（供main.dart在进入后台时调用）
  Future<void> savePlaybackPositionBeforeBackground() async {
    debugPrint('💾 进入后台前保存播放位置...');
    await _saveCurrentPlaybackPosition();
  }

  /// 保存当前播放位置
  Future<void> _saveCurrentPlaybackPosition() async {
    if (_currentPlayingFile == null || _playlist.isEmpty) {
      return;
    }

    try {
      // ✅ 优化：直接使用当前播放列表ID，避免遍历查找
      String playlistId = _currentPlaylistId ?? 'current';
      
      await _databaseService.saveLastPlayedPosition(
        playlistId: playlistId,
        songIndex: _currentIndex,
        position: _position,
        duration: _duration > Duration.zero ? _duration : null,
      );
    } catch (e) {
      debugPrint('⚠️ 保存播放位置失败: $e');
    }
  }

  // 定时器
  void setSleepTimer(Duration duration) {
    _timerService.setSleepTimer(duration);
    notifyListeners();
    debugPrint('⏰ 睡眠定时器已设置: ${_formatDuration(duration)}');
  }
  
  /// 获取睡眠定时器剩余时间
  Duration? get sleepTimerRemaining => _timerService.sleepTimerRemaining;
  
  /// 获取倒计时更新流（支持睡眠定时器和文件计数定时器）
  Stream<TimerInfo?> get countdownUpdateStream => _timerService.countdownUpdateStream;
  
  /// 获取文件计数信息
  int get playedFilesCount => _timerService.playedFilesCount;
  int get maxFilesCount => _timerService.maxFilesCount;
  bool get isFileCountTimerActive => _timerService.isFileCountTimerActive;

  void setFileCountTimer(int count) {
    _timerService.setFileCountTimer(count);
    notifyListeners();
    debugPrint('📁 文件计数定时器已设置: $count 个文件');
  }

  void stopTimer() {
    _timerService.stop();
    notifyListeners();
    debugPrint('⏰ 定时器已取消');
  }
  
  /// 格式化时长显示
  String _formatDuration(Duration d) {
    if (d.inHours > 0) {
      return '${d.inHours}小时${d.inMinutes % 60}分钟';
    }
    return '${d.inMinutes}分钟';
  }

  // 从 JSON 文本导入播放列表与 SSH 服务器（设置 → 备份与恢复）
  Future<PlaylistImportResult> importPlaylistsFromJson(String raw) async {
    final result = await _playlistTransferService.importFromJson(raw);
    // 通知“已保存”页面重新加载
    _playlistsRevision.value++;
    // 备份可能带有新的 SSH 服务器，同步刷新到界面
    if (result.sshConfigCount > 0) {
      await _loadSSHConfigs();
    }
    return result;
  }

  // 保存播放列表到数据库
  Future<void> savePlaylistToDatabase(String name) async {
    final playlist = await _databaseService.createPlaylist(name);
    
    // ✅ 修复：根据当前模式保存正确的sshConfigId和路径信息
    String? sshConfigIdToSave;
    Map<String, dynamic>? sshSnapshot;
    
    if (_isLocalMode) {
      // 本地模式：不保存SSH配置
      sshConfigIdToSave = null;
      sshSnapshot = null;
      debugPrint('💾 保存本地播放列表（无SSH配置）');
    } else if (_activeSSHConfig != null) {
      // SSH模式：保存SSH配置快照和当前路径
      sshConfigIdToSave = _activeSSHConfig!.id;
      sshSnapshot = {
        'id': _activeSSHConfig!.id,
        'host': _activeSSHConfig!.host,
        'port': _activeSSHConfig!.port,
        'username': _activeSSHConfig!.username,
        'name': _activeSSHConfig!.name,
        'currentPath': _currentPath,  // ✅ 新增：保存当前浏览路径
        // 注意：不保存密码，用户需要重新输入或使用密钥
      };
      
      await _databaseService.updatePlaylistSSHConfig(
        playlist.id,
        _activeSSHConfig!.id,
        sshSnapshot,
      );
      
      debugPrint('💾 保存SSH播放列表: ${_activeSSHConfig!.name} (${_activeSSHConfig!.host}), 路径=$_currentPath');
    } else {
      // 异常情况：非本地模式但没有活跃SSH配置
      sshConfigIdToSave = null;
      sshSnapshot = null;
      debugPrint('⚠️ 警告：非本地模式但无活跃SSH配置，按本地模式保存');
    }
    
    for (final file in _playlist) {
      final item = PlaylistItem(
        sshConfigId: sshConfigIdToSave ?? '',
        filePath: file.path,
        fileName: file.name,
        addedAt: DateTime.now(),
      );
      await _databaseService.addPlaylistItem(playlist.id, item);
    }
    
    // 通知“已保存”页面重新加载
    _playlistsRevision.value++;

    debugPrint('✅ 播放列表已保存: $name (${_playlist.length} 首歌曲), 模式=${_isLocalMode ? "本地" : "SSH"}');
  }

  /// 从数据库加载播放列表
  Future<void> loadPlaylist(Playlist playlist) async {
    debugPrint('📋 ========== 开始加载播放列表 ==========');
    debugPrint('📋 播放列表名称: ${playlist.name}');
    debugPrint('📋 SSH配置ID: ${playlist.sshConfigId ?? "空（本地模式）"}');
    
    // ✅ 关键修复：根据播放列表的sshConfigId判断并切换模式
    final isLocalPlaylist = playlist.sshConfigId == null || playlist.sshConfigId!.isEmpty;
    
    if (isLocalPlaylist) {
      // 本地播放列表：切换到本地模式
      debugPrint('🔄 检测到本地播放列表，切换到本地模式');
      if (!_isLocalMode) {
        await switchToLocalMode();
      }
    } else {
      // SSH播放列表：尝试切换到SSH模式并连接
      debugPrint('🔄 检测到SSH播放列表，尝试切换到SSH模式');
      if (_isLocalMode) {
        await switchToSSHMode();
      }
      
      // 如果有SSH配置快照，尝试恢复连接配置和路径
      if (playlist.sshConfigSnapshot != null && !_isSSHConnected) {
        debugPrint('🔗 尝试使用保存的SSH配置重新连接...');
        try {
          final snapshot = playlist.sshConfigSnapshot!;
          
          // ✅ 提取保存的路径
          final savedPath = snapshot['currentPath'] as String? ?? '/';
          debugPrint('📍 保存的路径: $savedPath');
          
          // 设置活动配置
          _activeSSHConfig = SSHConfig(
            id: playlist.sshConfigId!,
            name: snapshot['name'] as String? ?? '恢复的连接',
            host: snapshot['host'] as String,
            port: snapshot['port'] as int? ?? 22,
            username: snapshot['username'] as String,
            password: '', // 密码需要用户重新输入
            initialPath: savedPath,  // ✅ 恢复保存的路径
          );
          
          // ✅ 恢复当前路径
          _currentPath = savedPath;
          debugPrint('✅ SSH配置已恢复，路径=$_currentPath（需重新输入密码以连接）');
        } catch (e) {
          debugPrint('❌ 恢复SSH配置失败: $e');
        }
      } else if (_isSSHConnected && _activeSSHConfig != null) {
        // 如果已经连接，但快照中有路径信息，也更新路径
        if (playlist.sshConfigSnapshot != null) {
          final savedPath = playlist.sshConfigSnapshot!['currentPath'] as String?;
          if (savedPath != null && savedPath != '/') {
            _currentPath = savedPath;
            debugPrint('📍 恢复到保存的路径: $_currentPath');
          }
        }
      }
    }
    
    // ✅ 关键修复：记录当前播放列表ID，用于查询该列表的断点
    _currentPlaylistId = playlist.id;
    
    // 清空当前播放列表
    _playlist.clear();
    _currentIndex = 0;
    _currentPlayingFile = null;
    
    debugPrint('📊 播放列表中共有 ${playlist.items.length} 个项目');
    
    // ✅ 关键修复：分批添加文件到播放列表，避免UI阻塞
    const batchSize = 100; // 每批处理100个文件
    final totalItems = playlist.items.length;
    
    for (int i = 0; i < totalItems; i += batchSize) {
      final end = (i + batchSize < totalItems) ? i + batchSize : totalItems;
      final batch = playlist.items.sublist(i, end);
      
      for (final item in batch) {
        // ✅ 关键修复：根据 sshConfigId 判断文件来源类型
        final isSSHFile = item.sshConfigId.isNotEmpty;
        final sourceType = isSSHFile ? FileSourceType.ssh : FileSourceType.local;
        
        final mediaFile = MediaFile.file(
          item.filePath, 
          item.fileName,
          sourceType: sourceType, // ✅ 设置正确的来源类型
        );
        
        // ✅ 添加调试日志：验证文件对象属性
        if (i == 0 && batch.indexOf(item) == 0) {
          debugPrint('📄 示例文件: name=${mediaFile.name}, path=${mediaFile.path}, isMedia=${mediaFile.isMedia}, sourceType=${mediaFile.sourceType}');
        }
        
        _playlist.add(mediaFile);
      }

      // 让出控制权给UI线程，保持界面响应
      await Future.delayed(Duration.zero);
      notifyListeners();
      
      if (end % 100 == 0 || end == totalItems) {
        debugPrint('📋 已加载 $end/$totalItems 个文件到播放列表');
      }
    }
    
    debugPrint('✅ 播放列表已加载: ${playlist.name} (${_playlist.length} 首歌曲)');
    debugPrint('✅ 当前模式: ${_isLocalMode ? "本地" : "SSH"}');
    debugPrint('📋 ========== 播放列表加载完成 ==========');
  }

  /// 恢复指定播放列表的上次播放位置

  /// 从播放列表中播放指定索引的歌曲
  Future<void> playFromPlaylist(int index) async {
    if (index < 0 || index >= _playlist.length) {
      debugPrint('❌ 无效的播放列表索引: $index (列表长度: ${_playlist.length})');
      return;
    }
    
    _currentIndex = index;
    final file = _playlist[index];
    _currentPlayingFile = file;
    
    // ✅ 添加详细调试日志
    debugPrint('▶️ 从播放列表播放: ${file.name}');
    debugPrint('📍 文件路径: ${file.path}');
    debugPrint('🎵 isMedia: ${file.isMedia}, isAudio: ${file.isAudio}, isVideo: ${file.isVideo}');
    debugPrint('📂 isDirectory: ${file.isDirectory}');
    
    await playMedia(file);
  }

  // 辅助方法

  @override
  void dispose() {
    _resumeRetryTimer?.cancel();
    _cacheService.cancelAll();
    _networkMonitor.dispose();
    _sshService.dispose();
    _audioPlayerService.dispose();
    _timerService.dispose();
    _databaseService.close();
    _playlistsRevision.dispose();
    super.dispose();
  }

  /// 检查当前播放列表是否有上次播放位置记录
  Future<bool> hasPendingRestoreForCurrentPlaylist() async {
    if (_currentPlaylistId == null || _currentPlaylistId!.isEmpty) {
      return false;
    }
    
    final lastPosition = await _databaseService.getLastPlayedPosition(_currentPlaylistId!);
    if (lastPosition == null) {
      return false;
    }
    
    // 验证索引是否有效
    final songIndex = lastPosition['songIndex'] as int;
    if (songIndex < 0 || songIndex >= _playlist.length) {
      debugPrint('⚠️ 播放位置索引超出范围: $songIndex / ${_playlist.length}');
      return false;
    }
    
    return true;
  }

  /// 获取当前播放列表的待恢复信息
  Future<Map<String, dynamic>?> getPendingRestoreInfoForCurrentPlaylist() async {
    if (_currentPlaylistId == null || _currentPlaylistId!.isEmpty) {
      return null;
    }
    
    final lastPosition = await _databaseService.getLastPlayedPosition(_currentPlaylistId!);
    if (lastPosition == null) {
      return null;
    }
    
    final songIndex = lastPosition['songIndex'] as int;
    final positionMs = lastPosition['position'] as int;
    
    // 验证索引有效性
    if (songIndex < 0 || songIndex >= _playlist.length) {
      debugPrint('⚠️ 播放位置索引超出范围: $songIndex / ${_playlist.length}');
      return null;
    }
    
    return {
      'songIndex': songIndex,
      'positionMs': positionMs,
    };
  }

  /// 执行恢复播放（基于当前播放列表的上次位置）
  Future<void> restoreAndPlay() async {
    if (_currentPlaylistId == null || _currentPlaylistId!.isEmpty) {
      debugPrint('⚠️ 没有当前播放列表');
      return;
    }

    try {
      // 获取当前播放列表的上次播放位置
      final restoreInfo = await getPendingRestoreInfoForCurrentPlaylist();
      if (restoreInfo == null) {
        debugPrint('⚠️ 当前播放列表没有待恢复的播放位置');
        return;
      }

      final songIndex = restoreInfo['songIndex'] as int;
      final positionMs = restoreInfo['positionMs'] as int;

      debugPrint('▶️ 开始恢复播放: 索引=$songIndex, 进度=${positionMs}ms');

      // 如果有 SSH 配置，先连接
      if (_activeSSHConfig != null && !_isSSHConnected) {
        await connectSSH(_activeSSHConfig!);
      }

      // 设置当前索引并播放
      if (songIndex >= 0 && songIndex < _playlist.length) {
        _currentIndex = songIndex;
        
        // 播放歌曲
        await playFromPlaylist(songIndex);
        
        // 等待播放器就绪后恢复进度
        await Future.delayed(const Duration(milliseconds: 1000));
        if (positionMs > 0) {
          await seekTo(Duration(milliseconds: positionMs));
          debugPrint('⏩ 恢复到进度: ${Duration(milliseconds: positionMs)}');
        }
      }
      
      debugPrint('✅ 播放位置恢复成功');
    } catch (e) {
      debugPrint('❌ 恢复播放失败: $e');
      rethrow;
    }
  }

  /// ✅ 确保前台服务已启动（首次播放时调用）
  Future<void> _ensureForegroundServiceStarted() async {
    // ✅ 前台服务只需启动一次。旧实现每次 playMedia 都 start + 等 800ms，
    // 直接拖慢每次切歌/播放的响应。
    if (_foregroundServiceStarted) return;

    try {
      debugPrint('🔧 首次启动前台服务...');
      await BackgroundService.start();
      _foregroundServiceStarted = true;
      
      // ✅ 仅首次等待服务完全启动并注册到系统
      // 这样可以确保即使立即杀死应用，onTaskRemoved也会被调用
      await Future.delayed(const Duration(milliseconds: 300));
      
      debugPrint('✅ 前台服务已启动，MediaSession已初始化');
    } catch (e) {
      // ✅ 失败后允许下次重试
      _foregroundServiceStarted = false;
      debugPrint('⚠️ 启动前台服务失败（可忽略）: $e');
      // 即使启动失败也继续，可能是服务已经运行或其他原因
    }
  }

  /// ✅ 更新 MediaSession 元数据（用于蓝牙设备显示曲目信息）
  void _updateMediaSessionMetadata(MediaFile file) {
    // 提取文件名作为标题（不含扩展名）
    final title = file.name.contains('.')
        ? file.name.substring(0, file.name.lastIndexOf('.'))
        : file.name;
    _pushMediaSessionMetadata(title, _duration);
  }

  /// ✅ 曲目时长解析完成后补发元数据
  ///
  /// 流式播放时 just_audio 要拿到文件头/Content-Length 才能算出总时长，
  /// 而开始播放那一刻推送的是上一曲的时长（或 0）。若不再补发，
  /// 蓝牙/车机会一直显示错误的曲目总长。
  void _refreshMediaSessionMetadataIfNeeded() {
    final title = _lastReportedMetadataTitle;
    if (title == null) return; // 还没推送过元数据
    final durationMs = _duration.inMilliseconds;
    if (durationMs <= 0) return; // 时长未知，等下一次
    if (durationMs == _lastReportedMetadataDurationMs) return;
    debugPrint('🎼 曲目时长已解析: $durationMs ms，补发 MediaSession 元数据');
    _pushMediaSessionMetadata(title, _duration);
  }

  /// 统一入口：推送曲目标题 + 时长到 MediaSession
  void _pushMediaSessionMetadata(String title, Duration duration) {
    final durationMs = duration.inMilliseconds;
    _lastReportedMetadataTitle = title;
    _lastReportedMetadataDurationMs = durationMs;
    try {
      MediaSessionService.updateMediaMetadata(
        title: title,
        artist: 'SSH Player', // 可以后续从文件元数据中读取
        album: null,
        duration: durationMs,
      ).then((_) {
        debugPrint('📻 MediaSession 元数据已更新: $title, 时长=${durationMs}ms');
      }).catchError((e) {
        debugPrint('⚠️ 更新 MediaSession 元数据失败: $e');
      });
    } catch (e) {
      debugPrint('⚠️ 更新 MediaSession 元数据异常: $e');
    }
  }

  /// ✅ 当前实际播放位置（播放器优先，回退到 UI 记录）
  int _resolveMediaSessionPositionMs() {
    final playerPosition = _audioPlayerService.currentPosition;
    final position =
        playerPosition > Duration.zero ? playerPosition : _position;
    return position.inMilliseconds;
  }

  /// ✅ 更新 MediaSession 播放状态
  void _updateMediaSessionPlaybackState({required bool isPlaying}) {
    try {
      final state = isPlaying 
          ? MediaSessionService.STATE_PLAYING 
          : MediaSessionService.STATE_PAUSED;
      
      // ✅ 用播放器真实位置，避免 UI 记录滞后导致车机进度跳变
      final positionMs = _resolveMediaSessionPositionMs();
      _lastMediaSessionPositionPush = DateTime.now();
      
      // 异步更新，不阻塞主流程
      MediaSessionService.updatePlaybackState(
        state: state,
        position: positionMs,
        speed: 1.0,
      ).then((_) {
        debugPrint('📻 MediaSession 播放状态已更新: ${isPlaying ? "播放中" : "暂停"}, 位置=${positionMs}ms');
      }).catchError((e) {
        debugPrint('⚠️ 更新 MediaSession 播放状态失败: $e');
      });
    } catch (e) {
      debugPrint('⚠️ 更新 MediaSession 播放状态异常: $e');
    }
  }

  /// ✅ 更新 MediaSession 播放位置（节流，避免频繁调用）
  void _updateMediaSessionPosition() {
    try {
      final state = _isPlaying 
          ? MediaSessionService.STATE_PLAYING 
          : MediaSessionService.STATE_PAUSED;
      
      final positionMs = _resolveMediaSessionPositionMs();
      
      // 异步更新，不阻塞主流程
      MediaSessionService.updatePlaybackState(
        state: state,
        position: positionMs,
        speed: 1.0,
      ).catchError((e) {
        // 静默失败，避免日志过多
      });
    } catch (e) {
      // 静默失败
    }
  }
}






