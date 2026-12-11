package com.audioplayer.ssh_audio_player

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.net.Uri
import android.os.Build
import android.os.PowerManager
import android.provider.Settings
import android.util.Log
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private val BATTERY_CHANNEL = "com.ssh_audio_player/battery_optimization"
    private val BACKGROUND_SERVICE_CHANNEL = "com.example.player/background_service"
    // ✅ 新增：媒体会话通道，用于更新曲目信息
    private val MEDIA_SESSION_CHANNEL = "com.example.player/media_session"
    // ✅ 新增：Android版本查询通道
    private val ANDROID_VERSION_CHANNEL = "android_version"
    
    // ✅ 媒体控制广播接收器
    private var mediaControlReceiver: BroadcastReceiver? = null
    
    // ✅ SSH检查广播接收器
    private var sshCheckReceiver: BroadcastReceiver? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        
        // ✅ Android版本查询通道
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, ANDROID_VERSION_CHANNEL).setMethodCallHandler { call, result ->
            when (call.method) {
                "getAndroidVersion" -> {
                    // 返回真实的Android API Level
                    result.success(Build.VERSION.SDK_INT)
                }
                else -> {
                    result.notImplemented()
                }
            }
        }
        
        // 电池优化通道
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, BATTERY_CHANNEL).setMethodCallHandler { call, result ->
            when (call.method) {
                "isIgnoringBatteryOptimizations" -> {
                    result.success(isIgnoringBatteryOptimizations())
                }
                "requestIgnoreBatteryOptimizations" -> {
                    requestIgnoreBatteryOptimizations()
                    result.success(null)
                }
                else -> {
                    result.notImplemented()
                }
            }
        }
        
        // 后台服务通道
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, BACKGROUND_SERVICE_CHANNEL).setMethodCallHandler { call, result ->
            when (call.method) {
                "startService" -> {
                    try {
                        val serviceIntent = Intent(this, BackgroundPlayerService::class.java)
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                            startForegroundService(serviceIntent)
                        } else {
                            startService(serviceIntent)
                        }
                        result.success(true)
                    } catch (e: Exception) {
                        result.error("SERVICE_ERROR", e.message, null)
                    }
                }
                "stopService" -> {
                    try {
                        val serviceIntent = Intent(this, BackgroundPlayerService::class.java)
                        stopService(serviceIntent)
                        result.success(true)
                    } catch (e: Exception) {
                        result.error("SERVICE_ERROR", e.message, null)
                    }
                }
                else -> {
                    result.notImplemented()
                }
            }
        }
        
        // ✅ 媒体会话通道 - 用于更新蓝牙设备显示的曲目信息
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, MEDIA_SESSION_CHANNEL).setMethodCallHandler { call, result ->
            when (call.method) {
                "updateMediaMetadata" -> {
                    try {
                        val title = call.argument<String>("title") ?: ""
                        val artist = call.argument<String>("artist")
                        val album = call.argument<String>("album")
                        val duration = call.argument<Int>("duration") ?: 0
                        
                        // 获取正在运行的服务实例
                        val serviceIntent = Intent(this, BackgroundPlayerService::class.java)
                        // 注意：这里需要通过静态方法或广播来更新服务中的 MediaSession
                        // 简化方案：直接通过 Application Context 访问单例
                        updateMediaSessionMetadata(title, artist, album, duration.toLong())
                        
                        result.success(true)
                    } catch (e: Exception) {
                        result.error("MEDIA_SESSION_ERROR", e.message, null)
                    }
                }
                "updatePlaybackState" -> {
                    try {
                        val state = call.argument<Int>("state") ?: 0
                        val position = call.argument<Int>("position") ?: 0
                        val speed = call.argument<Double>("speed") ?: 1.0
                        
                        updateMediaSessionPlaybackState(state, position.toLong(), speed.toFloat())
                        
                        result.success(true)
                    } catch (e: Exception) {
                        result.error("MEDIA_SESSION_ERROR", e.message, null)
                    }
                }
                else -> {
                    result.notImplemented()
                }
            }
        }
        
        // ✅ 注册媒体控制广播接收器
        registerMediaControlReceiver()
        
        // ✅ 注册SSH检查广播接收器
        registerSshCheckReceiver()
    }
    
    /**
     * ✅ 注册媒体控制广播接收器
     */
    private fun registerMediaControlReceiver() {
        mediaControlReceiver = object : BroadcastReceiver() {
            override fun onReceive(context: Context?, intent: Intent?) {
                val action = intent?.getStringExtra("action")
                // ✅ 关键修复：必须把系统强制标志一起转发，
                // 否则来电/音频焦点丢失导致的暂停会被当成"用户主动暂停"，
                // 影响后续恢复播放的判断
                val isSystemForced = intent?.getBooleanExtra("isSystemForced", false) ?: false
                // ✅ 是否允许“焦点/打断结束后自动续播”（来电为 true，其他应用抢焦点为 false）
                val allowAutoResume = intent?.getBooleanExtra("allowAutoResume", true) ?: true
                // ✅ 拖动目标位置（毫秒），仅 seek 命令使用
                val positionMs = intent?.getLongExtra("position", 0L) ?: 0L
                println("📡 MainActivity 收到媒体控制命令: $action (isSystemForced=$isSystemForced, allowAutoResume=$allowAutoResume, position=$positionMs)")

                // 通过 MethodChannel 将命令转发到 Flutter 层
                flutterEngine?.dartExecutor?.binaryMessenger?.let { messenger ->
                    val channel = MethodChannel(messenger, "com.audioplayer.ssh_audio_player/media_control")
                    channel.invokeMethod("onMediaControl", mapOf(
                        "action" to action,
                        "isSystemForced" to isSystemForced,
                        "allowAutoResume" to allowAutoResume,
                        "position" to positionMs
                    ))
                }
            }
        }
        
        val filter = IntentFilter("com.audioplayer.ssh_audio_player.MEDIA_CONTROL")
        
        // ✅ Android 14+ (API 34+) 要求指定 RECEIVER_EXPORTED 或 RECEIVER_NOT_EXPORTED
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            registerReceiver(mediaControlReceiver, filter, Context.RECEIVER_NOT_EXPORTED)
        } else {
            registerReceiver(mediaControlReceiver, filter)
        }
        
        println("✅ 媒体控制广播接收器已注册")
    }
    
    /**
     * ✅ 注销媒体控制广播接收器
     */
    private fun unregisterMediaControlReceiver() {
        mediaControlReceiver?.let {
            try {
                unregisterReceiver(it)
                println("🗑️ 媒体控制广播接收器已注销")
            } catch (e: Exception) {
                e.printStackTrace()
            }
        }
        mediaControlReceiver = null
    }
    
    /**
     * ✅ 注册SSH检查广播接收器
     * 当Native Service触发SSH检查时，通过此接收器通知Flutter层
     */
    private fun registerSshCheckReceiver() {
        sshCheckReceiver = object : BroadcastReceiver() {
            override fun onReceive(context: Context?, intent: Intent?) {
                println("📡 MainActivity 收到SSH检查请求")
                
                // 通过 MethodChannel 调用 Flutter 层的 SSH 检查方法
                flutterEngine?.dartExecutor?.binaryMessenger?.let { messenger ->
                    val channel = MethodChannel(messenger, "com.audioplayer.ssh_audio_player/ssh_check")
                    channel.invokeMethod("checkAndReconnect", null, object : io.flutter.plugin.common.MethodChannel.Result {
                        override fun success(result: Any?) {
                            println("✅ [Native] SSH检查结果: $result")
                        }
                        
                        override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) {
                            println("❌ [Native] SSH检查失败: $errorCode - $errorMessage")
                        }
                        
                        override fun notImplemented() {
                            println("⚠️ [Native] SSH检查方法未实现")
                        }
                    })
                }
            }
        }
        
        val filter = IntentFilter("com.audioplayer.ssh_audio_player.SSH_CHECK")
        
        // ✅ Android 14+ (API 34+) 要求指定 RECEIVER_EXPORTED 或 RECEIVER_NOT_EXPORTED
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            registerReceiver(sshCheckReceiver, filter, Context.RECEIVER_NOT_EXPORTED)
        } else {
            registerReceiver(sshCheckReceiver, filter)
        }
        
        println("✅ SSH检查广播接收器已注册")
    }
    
    /**
     * ✅ 注销SSH检查广播接收器
     */
    private fun unregisterSshCheckReceiver() {
        sshCheckReceiver?.let {
            try {
                unregisterReceiver(it)
                println("🗑️ SSH检查广播接收器已注销")
            } catch (e: Exception) {
                e.printStackTrace()
            }
        }
        sshCheckReceiver = null
    }
    
    /**
     * ✅ 更新 MediaSession 元数据（曲目标题等）
     */
    private fun updateMediaSessionMetadata(title: String, artist: String?, album: String?, duration: Long) {
        // 由于 Service 是独立组件，我们需要通过静态引用或单例模式访问
        // 这里使用简单的方式：通过 Application 上下文保存引用
        MediaSessionHelper.updateMetadata(title, artist, album, duration)
    }
    
    /**
     * ✅ 更新播放状态
     */
    private fun updateMediaSessionPlaybackState(state: Int, position: Long, speed: Float) {
        MediaSessionHelper.updatePlaybackState(state, position, speed)
    }

    private fun isIgnoringBatteryOptimizations(): Boolean {
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            val powerManager = getSystemService(Context.POWER_SERVICE) as? PowerManager
            powerManager?.isIgnoringBatteryOptimizations(packageName) ?: true
        } else {
            true // Android 6.0 以下不需要电池优化
        }
    }

    private fun requestIgnoreBatteryOptimizations() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            val intent = Intent().apply {
                action = Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS
                data = Uri.parse("package:$packageName")
            }
            startActivity(intent)
        }
    }

    override fun onDestroy() {
        super.onDestroy()
        Log.d("MainActivity", "🗑️ MainActivity onDestroy 被调用, isFinishing=$isFinishing, isChangingConfigurations=$isChangingConfigurations")

        // ✅ 关键修复：只在 Activity 真正结束（用户退出应用）时停服务。
        // 旧实现无条件 stopService，旋转屏幕/主题切换/系统回收导致的 Activity
        // 重建会把后台播放一起中断。
        if (isFinishing && !isChangingConfigurations) {
            try {
                val serviceIntent = Intent(this, BackgroundPlayerService::class.java)
                stopService(serviceIntent)
                Log.d("MainActivity", "✅ MainActivity: 已请求停止后台服务")
            } catch (e: Exception) {
                Log.e("MainActivity", "⚠️ MainActivity: 停止服务失败: ${e.message}")
            }
        } else {
            Log.d("MainActivity", "ℹ️ Activity 重建中，保留后台服务与播放状态")
        }
        
        try {
            // ✅ 注销广播接收器
            unregisterMediaControlReceiver()
            unregisterSshCheckReceiver()
        } catch (e: Exception) {
            Log.e("MainActivity", "⚠️ MainActivity: 注销广播接收器失败: ${e.message}")
        }
        
        Log.d("MainActivity", "✅ MainActivity 完全销毁")
    }

}

/**
 * ✅ MediaSession 辅助类，用于在 Activity 和 Service 之间共享 MediaSession
 */
object MediaSessionHelper {
    var backgroundService: BackgroundPlayerService? = null
    
    fun updateMetadata(title: String, artist: String?, album: String?, duration: Long) {
        println("📡 MediaSessionHelper.updateMetadata 被调用: title=$title")
        if (backgroundService == null) {
            println("❌ backgroundService 为 null，无法更新元数据")
        } else {
            println("✅ 找到 backgroundService 实例，开始更新")
            backgroundService?.updateMediaMetadata(title, artist, album, duration)
        }
    }
    
    fun updatePlaybackState(state: Int, position: Long, speed: Float) {
        println("📡 MediaSessionHelper.updatePlaybackState 被调用: state=$state")
        backgroundService?.updatePlaybackState(state, position, speed)
    }
}