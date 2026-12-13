import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../providers/app_provider.dart';

/// 设置页“备份与恢复”面板
///
/// 只负责展示说明与统计，用户选择后通过 `Navigator.pop` 返回 `'export'` 或 `'import'`，
/// 真正的文件选择与对话框由调用方（SettingsScreen）处理，避免在已关闭的
/// BottomSheet context 上弹窗。
class PlaylistTransferSheet extends StatelessWidget {
  const PlaylistTransferSheet({super.key});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    // ✅ 警告框配色随主题切换：深色模式用深橙底+亮橙字，
    // 避免浅色底继承深色主题的浅色文字导致看不清
    final warningBg = isDark
        ? Colors.orange.withValues(alpha: 0.15)
        : Colors.orange.shade50;
    final warningBorder = isDark
        ? Colors.orange.withValues(alpha: 0.45)
        : Colors.orange.shade200;
    final warningFg = isDark ? Colors.orange.shade200 : Colors.brown.shade800;
    return SafeArea(
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(20, 20, 20, 12),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Row(
              children: [
                Icon(Icons.import_export),
                SizedBox(width: 8),
                Text(
                  '备份与恢复',
                  style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
                ),
              ],
            ),
            const SizedBox(height: 12),
            // 直接 read 一次即可：面板生命周期很短，无需跟随播放状态重建
            FutureBuilder<_BackupStats>(
              future: _loadStats(context.read<AppProvider>()),
              builder: (context, snapshot) {
                if (snapshot.connectionState == ConnectionState.waiting) {
                  return const Text(
                    '正在统计备份内容...',
                    style: TextStyle(fontSize: 13),
                  );
                }
                final stats = snapshot.data;
                if (stats == null) {
                  return const Text(
                    '统计备份内容失败',
                    style: TextStyle(fontSize: 13, color: Colors.red),
                  );
                }
                return Text(
                  '已保存 ${stats.playlistCount} 个列表 / ${stats.itemCount} 首曲目 / '
                  '${stats.sshConfigCount} 台 SSH 服务器',
                  style: const TextStyle(fontSize: 13),
                );
              },
            ),
            const SizedBox(height: 10),
            Container(
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: warningBg,
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: warningBorder),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(Icons.warning_amber, size: 18, color: warningFg),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      '备份文件包含 SSH 地址、用户名、密码与私钥（明文），请妥善保管，勿随意分享。'
                      '导入时已存在的服务器会跳过，不会覆盖本机现有配置。',
                      style: TextStyle(fontSize: 12, height: 1.35, color: warningFg),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 8),
            Text(
              '播放列表同名时会自动添加“(导入)”后缀，不会覆盖现有列表。',
              style: TextStyle(
                fontSize: 12,
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 16),
            SizedBox(
              width: double.infinity,
              child: FilledButton.icon(
                onPressed: () => Navigator.pop(context, 'export'),
                icon: const Icon(Icons.upload_file),
                label: const Text('导出到文件'),
              ),
            ),
            const SizedBox(height: 8),
            SizedBox(
              width: double.infinity,
              child: OutlinedButton.icon(
                onPressed: () => Navigator.pop(context, 'import'),
                icon: const Icon(Icons.download),
                label: const Text('从文件导入'),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Future<_BackupStats> _loadStats(AppProvider provider) async {
    final playlists = await provider.databaseService.getPlaylists();
    final configs = await provider.databaseService.getSSHConfigs();
    return _BackupStats(
      playlistCount: playlists.length,
      itemCount: playlists.fold<int>(0, (sum, p) => sum + p.items.length),
      sshConfigCount: configs.length,
    );
  }
}

class _BackupStats {
  const _BackupStats({
    required this.playlistCount,
    required this.itemCount,
    required this.sshConfigCount,
  });

  final int playlistCount;
  final int itemCount;
  final int sshConfigCount;
}
