import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../providers/app_provider.dart';
import '../services/timer_service.dart';
import '../models/playlist_repeat_mode.dart';
import '../screens/fullscreen_player_screen.dart';

class BottomPlayerBar extends StatelessWidget {
  const BottomPlayerBar({super.key});

  @override
  Widget build(BuildContext context) {
    return Consumer<AppProvider>(
      builder: (context, provider, child) {
        // 如果没有正在播放的文件，隐藏底部栏
        if (provider.currentPlayingFile == null) {
          return const SizedBox.shrink();
        }

        return Container(
          decoration: BoxDecoration(
            color: Theme.of(context).cardColor,
            boxShadow: [
              BoxShadow(
                color: Colors.black.withOpacity(0.1),
                blurRadius: 8,
                offset: const Offset(0, -2),
              ),
            ],
          ),
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              // 进度条
              Column(
                children: [
                  SliderTheme(
                    data: SliderTheme.of(context).copyWith(
                      trackHeight: 3,
                      thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6),
                      overlayShape: const RoundSliderOverlayShape(overlayRadius: 12),
                    ),
                    child: Slider(
                      // ✅ duration 未知（0）时 max 兜底为 1，value 必须同步夹在区间内，
                      // 否则 position 先推进会触发 "value > max" 断言崩溃
                      value: provider.position.inMilliseconds.toDouble().clamp(
                            0,
                            provider.duration.inMilliseconds > 0
                                ? provider.duration.inMilliseconds.toDouble()
                                : 1,
                          ),
                      max: provider.duration.inMilliseconds.toDouble() > 0
                          ? provider.duration.inMilliseconds.toDouble()
                          : 1,
                      onChanged: (value) {
                        provider.seekTo(Duration(milliseconds: value.toInt()));
                      },
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Text(
                          _formatDuration(provider.position),
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                        Text(
                          _formatDuration(provider.duration),
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 4),
              // 播放控制按钮 - 分为两行显示以容纳更多按钮
              Column(
                children: [
                  // 第一行：主要控制按钮
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                    children: [
                      // 上一曲
                      IconButton(
                        icon: const Icon(Icons.skip_previous),
                        onPressed: provider.currentIndex > 0
                            ? () => provider.playPreviousInPlaylist()
                            : null,
                        tooltip: '上一曲',
                      ),
                      // 快退
                      IconButton(
                        icon: const Icon(Icons.replay_10),
                        onPressed: () => provider.seekBackward(const Duration(seconds: 10)),
                        tooltip: '快退10秒',
                      ),
                      // 播放/暂停
                      FloatingActionButton(
                        onPressed: () => provider.togglePlayPause(),
                        mini: true,
                        child: Icon(
                          provider.isPlaying ? Icons.pause : Icons.play_arrow,
                        ),
                      ),
                      // 快进
                      IconButton(
                        icon: const Icon(Icons.forward_10),
                        onPressed: () => provider.seekForward(const Duration(seconds: 10)),
                        tooltip: '快进10秒',
                      ),
                      // 下一曲
                      IconButton(
                        icon: const Icon(Icons.skip_next),
                        onPressed: provider.currentIndex < provider.playlist.length - 1 || 
                                   provider.repeatMode == PlaylistRepeatMode.all ||
                                   provider.repeatMode == PlaylistRepeatMode.one ||
                                   provider.repeatMode == PlaylistRepeatMode.shuffle
                            ? () => provider.playNextInPlaylist()
                            : null,
                        tooltip: '下一曲',
                      ),
                    ],
                  ),
                  
                  // 第二行：辅助控制按钮
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                    children: [
                      // ✅ 播放模式切换按钮
                      IconButton(
                        icon: Icon(_getRepeatModeIcon(provider.repeatMode)),
                        onPressed: () => provider.toggleRepeatMode(),
                        tooltip: _getRepeatModeTooltip(provider.repeatMode),
                        color: _getRepeatModeColor(provider.repeatMode),
                        iconSize: 20,
                      ),
                      // 停止
                      IconButton(
                        icon: const Icon(Icons.stop),
                        onPressed: () => provider.stopPlayback(),
                        tooltip: '停止',
                        iconSize: 20,
                      ),
                      // ✅ 全屏播放按钮（突出显示）
                      IconButton(
                        icon: const Icon(Icons.fullscreen),
                        onPressed: () {
                          Navigator.of(context).push(
                            MaterialPageRoute(
                              builder: (context) => const FullscreenPlayerScreen(),
                            ),
                          );
                        },
                        tooltip: '全屏播放',
                        iconSize: 28,
                        color: Theme.of(context).colorScheme.primary,
                      ),
                    ],
                  ),
                ],
              ),
              // 定时器指示器和退出按钮 (居右对齐)
              if (provider.currentPlayingFile != null)
                Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: Row(
                    children: [
                      const Spacer(),
                      // 定时器指示器
                      StreamBuilder<TimerInfo?>(
                        stream: provider.countdownUpdateStream,
                        initialData: provider.sleepTimerRemaining != null 
                            ? TimerInfo.sleep(remaining: provider.sleepTimerRemaining)
                            : null,
                        builder: (context, snapshot) {
                          final timerInfo = snapshot.data;
                          if (timerInfo == null) {
                            return const SizedBox.shrink();
                          }
                          
                          // 根据定时器类型显示不同的内容
                          Widget indicator;
                          
                          if (timerInfo.type == TimerType.sleep) {
                            // 睡眠定时器：显示倒计时
                            final remaining = timerInfo.remaining;
                            if (remaining == null || remaining <= Duration.zero) {
                              return const SizedBox.shrink();
                            }
                            
                            indicator = Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                const Icon(
                                  Icons.timer,
                                  size: 14,
                                  color: Colors.orange,
                                ),
                                const SizedBox(width: 4),
                                Text(
                                  _formatCountdown(remaining),
                                  style: const TextStyle(
                                    fontSize: 12,
                                    fontWeight: FontWeight.bold,
                                    color: Colors.orange,
                                  ),
                                ),
                              ],
                            );
                          } else {
                            // 文件计数定时器：显示进度
                            indicator = Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                const Icon(
                                  Icons.playlist_play,
                                  size: 14,
                                  color: Colors.blue,
                                ),
                                const SizedBox(width: 4),
                                Text(
                                  '${timerInfo.played}/${timerInfo.total}',
                                  style: const TextStyle(
                                    fontSize: 12,
                                    fontWeight: FontWeight.bold,
                                    color: Colors.blue,
                                  ),
                                ),
                              ],
                            );
                          }
                          
                          return GestureDetector(
                            onTap: () {
                              provider.stopTimer();
                              ScaffoldMessenger.of(context).showSnackBar(
                                SnackBar(
                                  content: Text(
                                    timerInfo.type == TimerType.sleep
                                        ? '⏰ 定时关闭已取消'
                                        : '📁 文件计数定时器已取消',
                                  ),
                                  duration: const Duration(seconds: 2),
                                ),
                              );
                            },
                            child: Container(
                              margin: const EdgeInsets.only(left: 8),
                              padding: const EdgeInsets.symmetric(
                                horizontal: 8,
                                vertical: 4,
                              ),
                              decoration: BoxDecoration(
                                color: timerInfo.type == TimerType.sleep
                                    ? Colors.orange.withOpacity(0.2)
                                    : Colors.blue.withOpacity(0.2),
                                borderRadius: BorderRadius.circular(12),
                                border: Border.all(
                                  color: timerInfo.type == TimerType.sleep
                                      ? Colors.orange
                                      : Colors.blue,
                                  width: 1,
                                ),
                              ),
                              child: indicator,
                            ),
                          );
                        },
                      ),
                    ],
                  ),
                ),
            ],
          ),
        );
      },
    );
  }

  String _formatDuration(Duration duration) {
    String twoDigits(int n) => n.toString().padLeft(2, '0');
    final hours = duration.inHours;
    final minutes = duration.inMinutes.remainder(60);
    final seconds = duration.inSeconds.remainder(60);
    
    if (hours > 0) {
      return '$hours:${twoDigits(minutes)}:${twoDigits(seconds)}';
    }
    return '${twoDigits(minutes)}:${twoDigits(seconds)}';
  }
  
  String _formatCountdown(Duration duration) {
    final hours = duration.inHours;
    final minutes = duration.inMinutes.remainder(60);
    final seconds = duration.inSeconds.remainder(60);
    
    if (hours > 0) {
      return '$hours:${minutes.toString().padLeft(2, '0')}:${seconds.toString().padLeft(2, '0')}';
    }
    return '${minutes.toString().padLeft(2, '0')}:${seconds.toString().padLeft(2, '0')}';
  }
  
  /// 获取播放模式图标
  IconData _getRepeatModeIcon(PlaylistRepeatMode mode) {
    switch (mode) {
      case PlaylistRepeatMode.off:
        return Icons.repeat_one_outlined;
      case PlaylistRepeatMode.all:
        return Icons.repeat;
      case PlaylistRepeatMode.one:
        return Icons.repeat_one;
      case PlaylistRepeatMode.shuffle:
        return Icons.shuffle;
    }
  }
  
  /// 获取播放模式提示文本
  String _getRepeatModeTooltip(PlaylistRepeatMode mode) {
    switch (mode) {
      case PlaylistRepeatMode.off:
        return '正常播放';
      case PlaylistRepeatMode.all:
        return '列表循环';
      case PlaylistRepeatMode.one:
        return '单曲循环';
      case PlaylistRepeatMode.shuffle:
        return '随机播放';
    }
  }
  
  /// 获取播放模式颜色（深色背景下清晰可见）
  Color? _getRepeatModeColor(PlaylistRepeatMode mode) {
    switch (mode) {
      case PlaylistRepeatMode.off:
        return Colors.grey; // 灰色表示未激活
      case PlaylistRepeatMode.all:
      case PlaylistRepeatMode.one:
      case PlaylistRepeatMode.shuffle:
        return Colors.white; // 白色表示已激活，在深色背景下清晰
    }
  }
}
