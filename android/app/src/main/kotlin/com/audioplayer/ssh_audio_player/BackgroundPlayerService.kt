package com.audioplayer.ssh_audio_player

import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.media.MediaMetadata
import android.util.Log
import androidx.core.app.NotificationCompat
import android.support.v4.media.MediaMetadataCompat
import android.support.v4.media.session.MediaSessionCompat
import android.support.v4.media.session.PlaybackStateCompat
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.os.Build
import android.os.IBinder
import android.os.PowerManager
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.MethodChannel
// ✅ MediaStyle通知样式支持
import androidx.media.app.NotificationCompat as MediaNotificationCompat

class BackgroundPlayerService : Service() {

    companion object {
        private const val TAG = "BackgroundPlayerService"
        // ✅ SSH监控定时器间隔（30秒）
        private const val SSH_CHECK_INTERVAL_MS = 30_000L
        // ✅ 媒体控制防抖间隔（增加到 1000ms，避免车机按键快速连续触发）
        private const val MEDIA_CONTROL_DEBOUNCE_MS = 1000L
    }

    private lateinit var wakeLock: PowerManager.WakeLock
    private val CHANNEL_ID = "PlayerServiceChannel"
    private val NOTIFICATION_ID = 1
    
    // ✅ MethodChannel用于向Flutter层发送媒体控制命令
    private var mediaControlChannel: MethodChannel? = null
    
    // ✅ SSH监控MethodChannel
    private var sshCheckChannel: MethodChannel? = null
    
    // 网络回调，用于保持网络连接活跃
    private var networkCallback: ConnectivityManager.NetworkCallback? = null
    private var connectivityManager: ConnectivityManager? = null
    
    // ✅ MediaSessionCompat 用于向蓝牙设备广播媒体信息
    private var mediaSession: MediaSessionCompat? = null
    
    // ✅ 当前播放状态（用于构建通知）
    private var currentTitle: String = "SSH Player"
    private var isCurrentlyPlaying: Boolean = false
    
    // ✅ SSH监控定时器
    private val handler = Handler(Looper.getMainLooper())
    private var sshCheckRunnable: Runnable? = null
    
    // ✅ 音频焦点：统一由 Dart 层 audio_session 管理。
    // 原生层不再持有 AudioManager 焦点，避免同一应用内两个客户端互相打断。
    
    // ✅ 媒体控制防抖：记录上次处理时间，避免车机按键重复触发
    private var lastMediaControlTime: Long = 0

    override fun onCreate() {
        super.onCreate()
        println("🚀 BackgroundPlayerService onCreate 被调用")
        createNotificationChannel()
        
        // Acquire Wake Lock to keep CPU running
        val powerManager = getSystemService(POWER_SERVICE) as PowerManager
        wakeLock = powerManager.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "Player::WakeLock")
        wakeLock.setReferenceCounted(false)
        
        // ✅ 初始化音频管理器（已移除：音频焦点交由 Dart audio_session 统一管理）
        // Register network callback to keep network active
        registerNetworkCallback()
        
        // ✅ 初始化 MediaSessionCompat
        initializeMediaSession()
        
        // ✅ 关键修复：将当前服务实例保存到 MediaSessionHelper
        MediaSessionHelper.backgroundService = this
        println("✅ MediaSessionHelper.backgroundService 已设置为当前服务实例")
        
        // ✅ 启动SSH监控定时器
        startSshMonitoring()
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        // Start Foreground with Notification
        val notification = buildMediaStyleNotification().build()
        startForeground(NOTIFICATION_ID, notification)
        
        // Keep CPU on indefinitely (until service is stopped)
        if (!wakeLock.isHeld) {
            wakeLock.acquire() // 无超时限制，直到手动释放
        }

        return START_NOT_STICKY // ✅ 关键修复：改为 NOT_STICKY，避免系统自动重启服务
    }

    /**
     * ✅ 关键修复：当用户从最近任务中移除应用时调用
     * 必须在此停止播放和服务，防止后台继续播放
     */
    override fun onTaskRemoved(rootIntent: Intent?) {
        super.onTaskRemoved(rootIntent)
        Log.d(TAG, "🛑 应用被用户从最近任务中移除，停止服务和播放")
        // ✅ 关键修复：先通知 Flutter 层真正停止播放，再停服务。
        // 旧实现只 stopSelf()，通知消失后音频可能还在后台继续响。
        handleMediaControl("stop")
        stopSelf()
    }

    override fun onDestroy() {
        super.onDestroy()
        Log.d(TAG, "🗑️ BackgroundPlayerService onDestroy 被调用")
        
        // ✅ 停止SSH监控定时器
        stopSshMonitoring()
        
        // ✅ 确保释放 Wake Lock
        if (wakeLock.isHeld) {
            wakeLock.release()
            Log.d(TAG, "🔓 Wake Lock 已释放")
        }
        
        // ✅ 取消网络回调
        unregisterNetworkCallback()
        
        // ✅ 清理 MediaSession
        releaseMediaSession()
        
        // ✅ 清除引用
        MediaSessionHelper.backgroundService = null
        
        // ✅ 停止前台服务
        try {
            stopForeground(true)
            Log.d(TAG, "✅ 前台服务已停止")
        } catch (e: Exception) {
            Log.e(TAG, "⚠️ 停止前台服务失败: ${e.message}")
        }
        
        Log.d(TAG, "✅ BackgroundPlayerService 完全销毁")
    }

    override fun onBind(intent: Intent?): IBinder? {
        return null
    }

    /**
     * ✅ 初始化 MediaSessionCompat，使蓝牙设备能获取播放信息
     */
    private fun initializeMediaSession() {
        try {
            mediaSession = MediaSessionCompat(this, "RussSSHPlayer").apply {
                // 设置会话标志位
                setFlags(MediaSessionCompat.FLAG_HANDLES_MEDIA_BUTTONS or 
                        MediaSessionCompat.FLAG_HANDLES_TRANSPORT_CONTROLS)
                
                // ✅ 关键修复：设置初始播放状态，并明确声明支持的操作（actions）
                val initialState = PlaybackStateCompat.Builder()
                    .setActions(
                        PlaybackStateCompat.ACTION_PLAY or
                        PlaybackStateCompat.ACTION_PAUSE or
                        PlaybackStateCompat.ACTION_STOP or
                        PlaybackStateCompat.ACTION_SKIP_TO_NEXT or
                        PlaybackStateCompat.ACTION_SKIP_TO_PREVIOUS or
                        PlaybackStateCompat.ACTION_SEEK_TO
                    )
                    .setState(PlaybackStateCompat.STATE_PAUSED, 0, 1.0f)
                    .build()
                setPlaybackState(initialState)
                
                // ✅ 设置 MediaSession 回调，处理来自通知栏和蓝牙设备的控制命令
                setCallback(object : MediaSessionCompat.Callback() {
                    override fun onPlay() {
                        super.onPlay()
                        Log.d(TAG, "▶️ MediaSession: 收到播放命令")
                        
                        // ✅ 音频焦点由 Dart audio_session 统一处理，这里只负责转发命令
                        
                        // ✅ 防抖检查：避免车机按键快速连续触发
                        if (shouldDebounceMediaControl()) {
                            Log.w(TAG, "⚠️ MediaSession onPlay() 被防抖拦截（重复触发）")
                            return
                        }
                        
                        // ✅ 明确发送 play 命令，不使用 toggle
                        handleMediaControl("play")
                    }
                    
                    override fun onPause() {
                        super.onPause()
                        Log.d(TAG, "⏸️ MediaSession: 收到暂停命令")
                        
                        // ✅ 防抖检查：避免车机按键快速连续触发
                        if (shouldDebounceMediaControl()) {
                            Log.w(TAG, "⚠️ MediaSession onPause() 被防抖拦截（重复触发）")
                            return
                        }
                        
                        // ✅ 明确发送 pause 命令，不使用 toggle
                        handleMediaControl("pause")
                    }
                    
                    override fun onStop() {
                        super.onStop()
                        Log.d(TAG, "⏹️ MediaSession: 收到停止命令")
                        
                        // ✅ 防抖检查
                        if (shouldDebounceMediaControl()) {
                            Log.w(TAG, "⚠️ MediaSession onStop() 被防抖拦截（重复触发）")
                            return
                        }
                        
                        handleMediaControl("stop")
                    }
                    
                    override fun onSkipToNext() {
                        super.onSkipToNext()
                        Log.d(TAG, "⏭️ MediaSession: 收到下一曲命令")
                        
                        // ✅ 防抖检查
                        if (shouldDebounceMediaControl()) {
                            Log.w(TAG, "⚠️ MediaSession onSkipToNext() 被防抖拦截（重复触发）")
                            return
                        }
                        
                        handleMediaControl("next")
                    }
                    
                    override fun onSkipToPrevious() {
                        super.onSkipToPrevious()
                        Log.d(TAG, "⏮️ MediaSession: 收到上一曲命令")
                        
                        // ✅ 防抖检查
                        if (shouldDebounceMediaControl()) {
                            Log.w(TAG, "⚠️ MediaSession onSkipToPrevious() 被防抖拦截（重复触发）")
                            return
                        }
                        
                        handleMediaControl("previous")
                    }
                    
                    override fun onSeekTo(pos: Long) {
                        super.onSeekTo(pos)
                        Log.d(TAG, "⏩ MediaSession: 收到拖动命令 position=${pos}ms")
                        // ✅ 蓝牙/车机拖动进度条：必须转发给 Flutter 才能真正 seek，
                        // 否则车机 UI 与真实播放进度会不一致
                        handleMediaControl("seek", positionMs = pos)
                    }
                })
                
                // 激活会话
                isActive = true
                
                println("✅ MediaSessionCompat 已初始化，支持播放/暂停/停止/上一曲/下一曲")
            }
        } catch (e: Exception) {
            e.printStackTrace()
            println("❌ MediaSessionCompat 初始化失败: ${e.message}")
        }
    }
    
    // ✅ 音频焦点相关方法已移除：
    // 原生层曾自行 requestAudioFocus(AUDIOFOCUS_GAIN)，与 Dart audio_session
    // 形成两个焦点持有者，后申请者会让前一个收到 AUDIOFOCUS_LOSS，
    // 表现为播放中突然暂停、来电后无法自动续播。
    // 现在统一由 audio_session 在 Dart 层处理中断与恢复。


    /**
     * ✅ 处理媒体控制命令（通过 MethodChannel 转发到 Flutter 层）
     * @param action 控制动作（play/pause/stop等）
     * @param isSystemForced 是否是系统强制操作（如音频焦点丢失），默认为false（用户主动操作）
     * @param allowAutoResume 本次系统强制暂停后，是否允许焦点/打断结束后自动续播
     * @param positionMs 拖动/seek 目标位置（毫秒），仅对 seek 命令生效
     */
    private fun handleMediaControl(action: String, isSystemForced: Boolean = false, allowAutoResume: Boolean = true, positionMs: Long = 0L) {
        try {
            Log.d(TAG, "📡 准备发送媒体控制命令到Flutter: $action (isSystemForced=$isSystemForced)")
            
            // ✅ 关键修复：不在原生层申请/放弃音频焦点。
            // 焦点统一由 Dart 层 audio_session 管理，避免同一应用内两个
            // AudioManager 客户端互相触发 AUDIOFOCUS_LOSS 把自己打断。
            // 媒体按键仍经 MediaSession → 广播 → Flutter 正常转发。
            if (action == "focus_gained") {
                Log.d(TAG, "ℹ️ 收到焦点恢复信号，转发给 Flutter 层处理自动续播")
            }
            
            // ✅ 更新防抖时间戳
            // focus_gained / seek 不是按键类命令，不能占用防抖时间戳，
            // 否则会拦截紧接着的系统/用户播放命令。
            if (action != "focus_gained" && action != "seek") {
                val oldTime = lastMediaControlTime
                lastMediaControlTime = System.currentTimeMillis()
                Log.d(TAG, "🕒 更新防抖时间戳: $oldTime -> $lastMediaControlTime")
            }
            
            // ✅ 通过广播发送媒体控制命令
            val intent = Intent("com.audioplayer.ssh_audio_player.MEDIA_CONTROL").apply {
                putExtra("action", action)
                putExtra("isSystemForced", isSystemForced) // ✅ 传递系统强制标志
                putExtra("allowAutoResume", allowAutoResume) // ✅ 传递“是否允许自动续播”标志
                putExtra("position", positionMs) // ✅ 拖动目标位置（毫秒）
                setPackage(packageName)
            }
            sendBroadcast(intent)
            Log.d(TAG, "📤 已广播媒体控制命令: $action (isSystemForced=$isSystemForced)")
        } catch (e: Exception) {
            Log.e(TAG, "❌ 发送媒体控制命令失败: ${e.message}")
        }
    }
    
    /**
     * ✅ 检查是否应该防抖媒体控制命令
     * @return true 表示应该拦截（重复触发），false 表示可以执行
     */
    private fun shouldDebounceMediaControl(): Boolean {
        val currentTime = System.currentTimeMillis()
        val timeSinceLastControl = currentTime - lastMediaControlTime
        
        if (timeSinceLastControl < MEDIA_CONTROL_DEBOUNCE_MS) {
            Log.d(TAG, "⏱️ 媒体控制防抖: 距离上次触发仅 ${timeSinceLastControl}ms (阈值: ${MEDIA_CONTROL_DEBOUNCE_MS}ms) - 拦截")
            return true
        }
        
        Log.d(TAG, "✅ 媒体控制防抖检查通过: 距离上次触发 ${timeSinceLastControl}ms (阈值: ${MEDIA_CONTROL_DEBOUNCE_MS}ms)")
        return false
    }

    /**
     * ✅ 构建带媒体控制按钮的通知
     */
    private fun buildMediaStyleNotification(): NotificationCompat.Builder {
        // 创建点击通知时打开应用的 PendingIntent
        val openAppIntent = packageManager.getLaunchIntentForPackage(packageName)
        val pendingIntent = PendingIntent.getActivity(
            this,
            0,
            openAppIntent,
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
        )
        
        // ✅ 创建媒体控制动作的 PendingIntent
        val playIntent = createMediaControlPendingIntent("play")
        val pauseIntent = createMediaControlPendingIntent("pause")
        val stopIntent = createMediaControlPendingIntent("stop")
        val nextIntent = createMediaControlPendingIntent("next")
        val previousIntent = createMediaControlPendingIntent("previous")
        
        // 根据播放状态选择显示播放或暂停按钮
        val playbackAction = if (isCurrentlyPlaying) {
            NotificationCompat.Action(
                android.R.drawable.ic_media_pause,
                "Pause",
                pauseIntent
            )
        } else {
            NotificationCompat.Action(
                android.R.drawable.ic_media_play,
                "Play",
                playIntent
            )
        }
        
        // ✅ 使用MediaStyle通知样式，支持小米"超级岛"等功能
        return NotificationCompat.Builder(this, CHANNEL_ID)
            .setContentTitle(currentTitle)
            .setContentText("SSH Player - Playing")
            .setSmallIcon(android.R.drawable.ic_media_play)
            .setContentIntent(pendingIntent)
            .setOngoing(true) // 设置为持续通知，防止被清除
            .setVisibility(NotificationCompat.VISIBILITY_PUBLIC) // 锁屏可见
            // 添加媒体控制按钮
            .addAction(
                android.R.drawable.ic_media_previous,
                "Previous",
                previousIntent
            )
            .addAction(playbackAction)
            .addAction(
                android.R.drawable.ic_media_next,
                "Next",
                nextIntent
            )
            .addAction(
                android.R.drawable.ic_menu_close_clear_cancel,
                "Stop",
                stopIntent
            )
            // ✅ 关键：设置MediaStyle样式并关联MediaSession，激活小米"超级岛"
            .setStyle(MediaNotificationCompat.MediaStyle()
                .setMediaSession(mediaSession!!.sessionToken)
                .setShowActionsInCompactView(0, 1, 2)) // 在紧凑视图中显示前3个按钮
    }
    
    /**
     * ✅ 创建媒体控制 PendingIntent
     */
    private fun createMediaControlPendingIntent(action: String): PendingIntent {
        val intent = Intent("com.audioplayer.ssh_audio_player.MEDIA_CONTROL").apply {
            putExtra("action", action)
            setPackage(packageName)
        }
        
        return PendingIntent.getBroadcast(
            this,
            action.hashCode(), // 使用 action 的哈希码作为 requestCode，确保唯一性
            intent,
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
        )
    }

    /**
     * ✅ 更新通知内容（当播放状态或曲目变化时调用）
     */
    fun updateNotification(title: String, isPlaying: Boolean) {
        currentTitle = title
        isCurrentlyPlaying = isPlaying
        
        // 重新构建并更新通知
        val notification = buildMediaStyleNotification().build()
        val notificationManager = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        notificationManager.notify(NOTIFICATION_ID, notification)
        
        println("🔔 通知已更新: $title, 播放状态: ${if (isPlaying) "播放中" else "暂停"}")
    }

    /**
     * ✅ 更新媒体元数据（曲目标题、艺术家等）
     * 此方法将通过 MethodChannel 从 Flutter 层调用
     */
    fun updateMediaMetadata(title: String, artist: String?, album: String?, duration: Long) {
        try {
            println("📻 开始更新媒体元数据: title=$title, artist=$artist, duration=$duration")
            
            mediaSession?.let { session ->
                val metadata = MediaMetadataCompat.Builder()
                    .putString(MediaMetadataCompat.METADATA_KEY_TITLE, title)
                    .putString(MediaMetadataCompat.METADATA_KEY_ARTIST, artist ?: "Unknown Artist")
                    .putString(MediaMetadataCompat.METADATA_KEY_ALBUM, album ?: "Unknown Album")
                    .putLong(MediaMetadataCompat.METADATA_KEY_DURATION, duration)
                    .build()
                
                session.setMetadata(metadata)
                println("✅ MediaSessionCompat 元数据已设置: $title")
                
                // ✅ 同时更新通知
                println("🔔 准备更新通知...")
                updateNotification(title, isCurrentlyPlaying)
                
                println("📻 MediaSessionCompat 元数据更新完成: $title")
            } ?: run {
                println("❌ MediaSessionCompat 未初始化，无法更新元数据")
            }
        } catch (e: Exception) {
            e.printStackTrace()
            println("❌ 更新媒体元数据失败: ${e.message}")
        }
    }

    /**
     * ✅ 更新播放状态
     */
    fun updatePlaybackState(state: Int, position: Long, speed: Float) {
        try {
            mediaSession?.let { session ->
                // ✅ 关键修复：构建播放状态时必须包含 actions，否则蓝牙设备无法识别可用操作
                val playbackState = PlaybackStateCompat.Builder()
                    .setActions(
                        PlaybackStateCompat.ACTION_PLAY or
                        PlaybackStateCompat.ACTION_PAUSE or
                        PlaybackStateCompat.ACTION_STOP or
                        PlaybackStateCompat.ACTION_SKIP_TO_NEXT or
                        PlaybackStateCompat.ACTION_SKIP_TO_PREVIOUS or
                        PlaybackStateCompat.ACTION_SEEK_TO
                    )
                    .setState(state, position, speed)
                    .build()
                
                session.setPlaybackState(playbackState)
                
                val stateChanged = isCurrentlyPlaying != (state == PlaybackStateCompat.STATE_PLAYING)
                isCurrentlyPlaying = (state == PlaybackStateCompat.STATE_PLAYING)
                
                // ✅ 只在播放/暂停切换时重建通知；位置更新每秒一次，
                // 每次都重建通知会让通知栏/车机画面持续闪动
                if (stateChanged) {
                    updateNotification(currentTitle, isCurrentlyPlaying)
                }
                
                println("📻 MediaSessionCompat 播放状态已更新: state=$state, position=$position")
            }
        } catch (e: Exception) {
            e.printStackTrace()
            println("❌ 更新播放状态失败: ${e.message}")
        }
    }

    /**
     * ✅ 释放 MediaSession 资源
     */
    private fun releaseMediaSession() {
        try {
            mediaSession?.let {
                it.isActive = false
                it.release()
                println("🗑️ MediaSession 已释放")
            }
            mediaSession = null
        } catch (e: Exception) {
            e.printStackTrace()
        }
    }

    /**
     * 注册网络回调以保持网络连接活跃
     */
    private fun registerNetworkCallback() {
        try {
            connectivityManager = getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager
            
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.LOLLIPOP) {
                val networkRequest = NetworkRequest.Builder()
                    .addCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
                    .addTransportType(NetworkCapabilities.TRANSPORT_WIFI)
                    .addTransportType(NetworkCapabilities.TRANSPORT_CELLULAR)
                    .build()
                
                networkCallback = object : ConnectivityManager.NetworkCallback() {
                    override fun onAvailable(network: Network) {
                        super.onAvailable(network)
                        // 网络可用时可以做些事情（可选）
                    }
                    
                    override fun onLost(network: Network) {
                        super.onLost(network)
                        // 网络丢失时的处理（可选）
                    }
                }
                
                connectivityManager?.registerNetworkCallback(networkRequest, networkCallback!!)
            }
        } catch (e: Exception) {
            e.printStackTrace()
        }
    }
    
    /**
     * 取消注册网络回调
     */
    private fun unregisterNetworkCallback() {
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.LOLLIPOP) {
                networkCallback?.let {
                    connectivityManager?.unregisterNetworkCallback(it)
                }
            }
        } catch (e: Exception) {
            e.printStackTrace()
        }
    }

    private fun createNotificationChannel() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val serviceChannel = NotificationChannel(
                CHANNEL_ID,
                "Player Service Channel",
                NotificationManager.IMPORTANCE_LOW // 低重要性，减少打扰
            ).apply {
                description = "Keeps SSH connection and playback alive in background"
                lockscreenVisibility = android.app.Notification.VISIBILITY_PRIVATE
            }
            val manager = getSystemService(NotificationManager::class.java)
            manager.createNotificationChannel(serviceChannel)
        }
    }
    
    /**
     * ✅ 启动SSH监控定时器
     * 每30秒通过MethodChannel调用Flutter层的SSH检查方法
     */
    private fun startSshMonitoring() {
        println("💓 启动SSH监控定时器（间隔: ${SSH_CHECK_INTERVAL_MS / 1000}秒）")
        
        sshCheckRunnable = object : Runnable {
            override fun run() {
                try {
                    println("🔍 [Native] 定时触发SSH连接检查...")
                    
                    // ✅ 通过MethodChannel调用Flutter层的方法
                    // 注意：这里需要获取FlutterEngine的MethodChannel
                    // 由于Service中无法直接访问FlutterEngine，我们通过广播通知MainActivity
                    
                    val intent = Intent("com.audioplayer.ssh_audio_player.SSH_CHECK").apply {
                        setPackage(packageName)
                    }
                    sendBroadcast(intent)
                    println("📤 [Native] 已广播SSH检查请求")
                    
                } catch (e: Exception) {
                    Log.e(TAG, "❌ SSH监控执行失败: ${e.message}")
                    e.printStackTrace()
                }
                
                // 继续调度下一次执行
                handler.postDelayed(this, SSH_CHECK_INTERVAL_MS)
            }
        }
        
        // 立即执行第一次检查，然后每隔30秒执行一次
        handler.post(sshCheckRunnable!!)
    }
    
    /**
     * ✅ 停止SSH监控定时器
     */
    private fun stopSshMonitoring() {
        println("🛑 停止SSH监控定时器")
        sshCheckRunnable?.let {
            handler.removeCallbacks(it)
        }
        sshCheckRunnable = null
    }
}
