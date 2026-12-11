import 'dart:async';
import 'package:flutter/foundation.dart';

class TimerService {
  Timer? _sleepTimer;
  Timer? _countdownUpdateTimer; // 用于每秒更新倒计时的定时器
  
  int _maxFiles = 0;
  int _playedFiles = 0;
  Duration? _sleepTimerDuration; // 保存初始的定时时长
  DateTime? _sleepTimerStartTime; // 记录定时器开始时间
  
  final _timerCompleteController = StreamController<TimerType>.broadcast();
  Stream<TimerType> get timerCompleteStream => _timerCompleteController.stream;
  
  // 倒计时更新流，每秒发送一次剩余时间（睡眠定时器）或文件计数信息
  final _countdownUpdateController = StreamController<TimerInfo?>.broadcast();
  Stream<TimerInfo?> get countdownUpdateStream => _countdownUpdateController.stream;

  bool get isSleepTimerActive => _sleepTimer?.isActive ?? false;
  bool get isFileCountTimerActive => _maxFiles > 0;
  int get playedFilesCount => _playedFiles;
  int get maxFilesCount => _maxFiles;

  /// ✅ 统一出口：控制器已关闭时静默忽略，避免 dispose 后写入抛 StateError
  void _emitCountdown(TimerInfo? info) {
    if (!_countdownUpdateController.isClosed) {
      _countdownUpdateController.add(info);
    }
  }

  void _emitComplete(TimerType type) {
    if (!_timerCompleteController.isClosed) {
      _timerCompleteController.add(type);
    }
  }
  
  /// 获取睡眠定时器剩余时间
  Duration? get sleepTimerRemaining {
    if (_sleepTimer == null || !_sleepTimer!.isActive || _sleepTimerStartTime == null) {
      return null;
    }
    
    final elapsed = DateTime.now().difference(_sleepTimerStartTime!);
    final remaining = _sleepTimerDuration! - elapsed;
    
    return remaining > Duration.zero ? remaining : Duration.zero;
  }

  void setFileCountTimer(int maxFiles) {
    _maxFiles = maxFiles;
    _playedFiles = 0;
    
    debugPrint('📁 设置文件计数定时器: 播放 $maxFiles 个文件后停止');
    
    // 立即发送一次当前状态
    _emitCountdown(TimerInfo.fileCount(
      played: _playedFiles,
      total: _maxFiles,
    ));
  }

  void clearFileCountTimer() {
    _maxFiles = 0;
    _playedFiles = 0;
    _emitCountdown(null); // 通知 UI 清除
  }

  void incrementPlayedFiles() {
    // ✅ 未启用文件计数定时器时不计入
    if (_maxFiles <= 0) return;

    _playedFiles++;
    
    debugPrint('📁 已播放 $_playedFiles/$_maxFiles 个文件');
    
    // 发送更新到 UI
    _emitCountdown(TimerInfo.fileCount(
      played: _playedFiles,
      total: _maxFiles,
    ));
    
    if (_playedFiles >= _maxFiles) {
      debugPrint('📁 文件计数定时器到期，停止播放');
      // ✅ 先标记失效再派发完成事件，且不调用 stop()：
      // stop() 会立即推 null 把“n/n”计数清掉，属于 UI 闪烁。
      _maxFiles = 0;
      _emitComplete(TimerType.fileCount);
    }
  }

  void setSleepTimer(Duration duration) {
    // 取消之前的定时器
    _sleepTimer?.cancel();
    _countdownUpdateTimer?.cancel();
    
    // 保存初始设置
    _sleepTimerDuration = duration;
    _sleepTimerStartTime = DateTime.now();
    
    debugPrint('⏰ 设置睡眠定时器: ${_formatDuration(duration)}');
    
    // 启动主定时器（到时触发）
    _sleepTimer = Timer(duration, () {
      debugPrint('⏰ 睡眠定时器到期');
      _emitComplete(TimerType.sleep);
      _cleanupTimers();
    });
    
    // 启动倒计时更新定时器（每秒更新）
    _countdownUpdateTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
      final remaining = sleepTimerRemaining;
      if (remaining != null) {
        _emitCountdown(TimerInfo.sleep(remaining: remaining));
        
        // 如果时间到了，停止更新定时器
        if (remaining <= Duration.zero) {
          timer.cancel();
        }
      } else {
        timer.cancel();
      }
    });
    
    // 立即发送一次当前剩余时间
    _emitCountdown(TimerInfo.sleep(remaining: sleepTimerRemaining));
  }

  void stop() {
    _cleanupTimers();
    clearFileCountTimer();
  }

  void stopSleepTimer() {
    debugPrint('⏰ 取消睡眠定时器');
    _cleanupTimers();
  }
  
  /// 清理所有定时器
  void _cleanupTimers() {
    _sleepTimer?.cancel();
    _sleepTimer = null;
    _countdownUpdateTimer?.cancel();
    _countdownUpdateTimer = null;
    _sleepTimerDuration = null;
    _sleepTimerStartTime = null;
    _emitCountdown(null); // 通知 UI 定时器已清除
  }

  void dispose() {
    stop();
    if (!_timerCompleteController.isClosed) {
      _timerCompleteController.close();
    }
    if (!_countdownUpdateController.isClosed) {
      _countdownUpdateController.close();
    }
  }
  
  /// 格式化时长显示
  String _formatDuration(Duration d) {
    if (d.inHours > 0) {
      return '${d.inHours}小时${d.inMinutes % 60}分钟';
    }
    return '${d.inMinutes}分钟';
  }
}

enum TimerType {
  sleep,
  fileCount,
}

class TimerInfo {
  final TimerType type;
  final Duration? remaining; // 睡眠定时器剩余时间
  final int played; // 文件计数：已播放数量
  final int total; // 文件计数：总数量

  TimerInfo.sleep({
    required this.remaining,
  }) : type = TimerType.sleep,
       played = 0,
       total = 0;

  TimerInfo.fileCount({
    required this.played,
    required this.total,
  }) : type = TimerType.fileCount,
       remaining = null;

  @override
  String toString() {
    if (type == TimerType.sleep) {
      return 'TimerInfo.sleep(remaining: $remaining)';
    } else {
      return 'TimerInfo.fileCount(played: $played, total: $total)';
    }
  }
}
