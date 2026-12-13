import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:wakelock_plus/wakelock_plus.dart';
import '../providers/app_provider.dart';
import '../services/audio_player_base.dart';

/// 全屏播放屏幕
/// 功能：横屏、大字体显示秒数（秒表）、进度条、总时长、防止锁屏
class FullscreenPlayerScreen extends StatefulWidget {
  const FullscreenPlayerScreen({super.key});

  @override
  State<FullscreenPlayerScreen> createState() => _FullscreenPlayerScreenState();
}

class _FullscreenPlayerScreenState extends State<FullscreenPlayerScreen> with WidgetsBindingObserver {
  /// ✅ 拖动进度条时的临时值：拖动过程不 seek，松手才 seek，
  /// 否则每帧 seek 会造成流式数据量暴涨、画面/声音卡顿
  double? _dragValue;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    
    // ✅ 启用屏幕常亮，防止锁屏
    WakelockPlus.enable();
    debugPrint('✅ 屏幕常亮已启用');
    
    // ✅ 强制横屏
    SystemChrome.setPreferredOrientations([
      DeviceOrientation.landscapeLeft,
      DeviceOrientation.landscapeRight,
    ]);
    
    // ✅ 隐藏状态栏和导航栏，实现真正的全屏
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
  }

  @override
  void dispose() {
    // ✅ 恢复竖屏
    SystemChrome.setPreferredOrientations([
      DeviceOrientation.portraitUp,
      DeviceOrientation.portraitDown,
      DeviceOrientation.landscapeLeft,
      DeviceOrientation.landscapeRight,
    ]);
    
    // ✅ 恢复系统UI
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    
    // ✅ 禁用屏幕常亮
    WakelockPlus.disable();
    debugPrint('✅ 屏幕常亮已禁用');
    
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    super.didChangeAppLifecycleState(state);
    
    // ✅ 当应用恢复到前台时，重新启用屏幕常亮和横屏
    if (state == AppLifecycleState.resumed) {
      WakelockPlus.enable();
      SystemChrome.setPreferredOrientations([
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
      ]);
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      body: Consumer<AppProvider>(
        builder: (context, provider, child) {
          if (provider.currentPlayingFile == null) {
            return SafeArea(
              child: Column(
                children: [
                  // ✅ 返回按钮常显，空状态也能退出全屏
                  Align(
                    alignment: Alignment.centerLeft,
                    child: Padding(
                      padding: const EdgeInsets.all(8),
                      child: IconButton(
                        icon: const Icon(Icons.arrow_back, color: Colors.white, size: 28),
                        tooltip: '退出全屏',
                        onPressed: () => Navigator.of(context).pop(),
                      ),
                    ),
                  ),
                  const Expanded(
                    child: Center(
                      child: Text(
                        '没有正在播放的文件',
                        style: TextStyle(color: Colors.white, fontSize: 24),
                      ),
                    ),
                  ),
                ],
              ),
            );
          }

          return SafeArea(
            child: Column(
              children: [
                // ✅ 顶部：返回按钮（左上角常显，不会被内容挤出屏幕）+ 文件名
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                  child: Row(
                    children: [
                      IconButton(
                        icon: const Icon(Icons.arrow_back, color: Colors.white, size: 28),
                        tooltip: '退出全屏',
                        onPressed: () => Navigator.of(context).pop(),
                      ),
                      Expanded(
                        child: Text(
                          provider.currentPlayingFile!.name,
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 20,
                            fontWeight: FontWeight.w500,
                          ),
                          textAlign: TextAlign.center,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      // 与左侧返回按钮等宽，保证文件名视觉居中
                      const SizedBox(width: 48),
                    ],
                  ),
                ),

                // ✅ 中间：超大字体秒表，按剩余高度自适应缩放，
                // 避免固定 80px 在矮横屏上把底部控件顶出屏幕
                Expanded(
                  child: Center(
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: StreamBuilder<Duration>(
                        stream: provider.audioPlayerService.positionStream,
                        initialData: provider.position,
                        builder: (context, snapshot) {
                          final currentPosition = snapshot.data ?? Duration.zero;
                          return Text(
                            _formatTimeAsStopwatch(currentPosition),
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 80,
                              fontWeight: FontWeight.bold,
                              fontFamily: 'monospace',
                            ),
                          );
                        },
                      ),
                    ),
                  ),
                ),

                // ✅ 底部：进度条、总时长和控制按钮
                Padding(
                  padding: const EdgeInsets.fromLTRB(24, 8, 24, 16),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      // 进度条
                      StreamBuilder<Duration>(
                        stream: provider.audioPlayerService.positionStream,
                        initialData: provider.position,
                        builder: (context, positionSnapshot) {
                          final currentPosition = positionSnapshot.data ?? Duration.zero;
                          
                          return StreamBuilder<Duration>(
                            stream: provider.audioPlayerService.durationStream,
                            initialData: provider.duration,
                            builder: (context, durationSnapshot) {
                              final totalDuration = durationSnapshot.data ?? Duration.zero;
                              
                              return Column(
                                children: [
                                  SliderTheme(
                                    data: SliderTheme.of(context).copyWith(
                                      trackHeight: 6,
                                      thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 10),
                                      overlayShape: const RoundSliderOverlayShape(overlayRadius: 20),
                                      activeTrackColor: Colors.blueAccent,
                                      inactiveTrackColor: Colors.grey[800],
                                      thumbColor: Colors.blueAccent,
                                    ),
                                    child: Slider(
                                      value: (_dragValue ??
                                              (totalDuration.inMilliseconds > 0
                                                  ? currentPosition.inMilliseconds.toDouble()
                                                  : 0))
                                          .clamp(0, totalDuration.inMilliseconds.toDouble() > 0
                                              ? totalDuration.inMilliseconds.toDouble()
                                              : 1),
                                      max: totalDuration.inMilliseconds.toDouble() > 0
                                          ? totalDuration.inMilliseconds.toDouble()
                                          : 1,
                                      onChanged: (value) {
                                        // ✅ 只更新本地值，不触发 seek
                                        setState(() => _dragValue = value);
                                      },
                                      onChangeEnd: (value) {
                                        provider.seekTo(Duration(milliseconds: value.toInt()));
                                        setState(() => _dragValue = null);
                                      },
                                    ),
                                  ),
                                  
                                  // 时间显示：当前时间 / 总时长（右侧对齐）
                                  Padding(
                                    padding: const EdgeInsets.only(top: 8),
                                    child: Row(
                                      mainAxisAlignment: MainAxisAlignment.end,
                                      children: [
                                        Text(
                                          _formatDurationShort(currentPosition),
                                          style: const TextStyle(
                                            color: Colors.white70,
                                            fontSize: 16,
                                          ),
                                        ),
                                        const Text(
                                          ' / ',
                                          style: TextStyle(
                                            color: Colors.white54,
                                            fontSize: 16,
                                          ),
                                        ),
                                        Text(
                                          _formatDurationShort(totalDuration),
                                          style: const TextStyle(
                                            color: Colors.white70,
                                            fontSize: 16,
                                            fontWeight: FontWeight.bold,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                ],
                              );
                            },
                          );
                        },
                      ),
                      
                      const SizedBox(height: 12),
                      
                      // ✅ 控制按钮
                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                        children: [
                          // 快退10秒
                          IconButton(
                            icon: const Icon(Icons.replay_10, size: 40, color: Colors.white),
                            onPressed: () => provider.seekBackward(const Duration(seconds: 10)),
                          ),
                          
                          // 播放/暂停
                          StreamBuilder<PlayerState>(
                            stream: provider.audioPlayerService.playbackStateStream,
                            initialData: provider.isPlaying ? PlayerState.playing : PlayerState.paused,
                            builder: (context, snapshot) {
                              final state = snapshot.data ?? PlayerState.paused;
                              final isPlaying = state == PlayerState.playing;
                              return FloatingActionButton(
                                onPressed: () => provider.togglePlayPause(),
                                backgroundColor: Colors.blueAccent,
                                child: Icon(
                                  isPlaying ? Icons.pause : Icons.play_arrow,
                                  size: 50,
                                  color: Colors.white,
                                ),
                              );
                            },
                          ),
                          
                          // 快进10秒
                          IconButton(
                            icon: const Icon(Icons.forward_10, size: 40, color: Colors.white),
                            onPressed: () => provider.seekForward(const Duration(seconds: 10)),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ],
            ),
          );
        },
      ),
    );
  }

  /// 格式化为秒表样式：HH:MM:SS 或 MM:SS
  String _formatTimeAsStopwatch(Duration duration) {
    final hours = duration.inHours;
    final minutes = duration.inMinutes.remainder(60);
    final seconds = duration.inSeconds.remainder(60);
    
    if (hours > 0) {
      return '${_twoDigits(hours)}:${_twoDigits(minutes)}:${_twoDigits(seconds)}';
    }
    return '${_twoDigits(minutes)}:${_twoDigits(seconds)}';
  }

  /// 格式化时长（短格式）
  String _formatDurationShort(Duration duration) {
    final hours = duration.inHours;
    final minutes = duration.inMinutes.remainder(60);
    final seconds = duration.inSeconds.remainder(60);
    
    if (hours > 0) {
      return '${_twoDigits(hours)}:${_twoDigits(minutes)}:${_twoDigits(seconds)}';
    }
    return '${_twoDigits(minutes)}:${_twoDigits(seconds)}';
  }

  String _twoDigits(int n) => n.toString().padLeft(2, '0');
}
