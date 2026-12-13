import 'dart:convert';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../providers/app_provider.dart';
import '../services/playlist_transfer_service.dart';
import '../widgets/bottom_player_bar.dart';
import '../widgets/file_list_item.dart';
import '../widgets/playlist_transfer_sheet.dart';
import 'ssh_config_screen.dart';
import 'playlist_screen.dart';

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  int _currentIndex = 0;

  final List<Widget> _screens = [
    const FileBrowserScreen(),
    const PlaylistScreen(),
    const SettingsScreen(),
  ];

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: IndexedStack(
        index: _currentIndex,
        children: _screens,
      ),
      bottomNavigationBar: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          // ✅ 新增：在文件浏览器Tab显示当前目录路径
          if (_currentIndex == 0)
            Consumer<AppProvider>(
              builder: (context, provider, child) {
                // ✅ 关键修复：根据主题模式自动调整颜色
                final isDarkMode = Theme.of(context).brightness == Brightness.dark;
                final textColor = isDarkMode ? Colors.grey.shade200 : Colors.grey.shade900;
                final iconColor = provider.isLocalMode 
                    ? (isDarkMode ? Colors.blue.shade300 : Colors.blue.shade700)
                    : (isDarkMode ? Colors.green.shade300 : Colors.green.shade700);
                
                return Container(
                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                  color: Theme.of(context).cardColor.withOpacity(0.95),
                  child: Row(
                    children: [
                      Icon(
                        provider.isLocalMode ? Icons.phone_android : Icons.cloud,
                        size: 16,
                        color: iconColor,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          provider.currentPath,
                          style: TextStyle(
                            fontSize: 14,
                            color: textColor,
                            fontWeight: FontWeight.w600,
                          ),
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ],
                  ),
                );
              },
            ),
          const BottomPlayerBar(),
          NavigationBar(
            selectedIndex: _currentIndex,
            onDestinationSelected: (index) {
              setState(() {
                _currentIndex = index;
              });
              
              // ✅ 关键修复：切换到文件浏览器Tab时，强制刷新目录
              if (index == 0) {
                Future.delayed(const Duration(milliseconds: 100), () {
                  if (mounted) {
                    final provider = context.read<AppProvider>();
                    debugPrint('🔄 切换到文件浏览器Tab，触发刷新');
                    provider.forceRefreshCurrentDirectory();
                  }
                });
              }
            },
            destinations: const [
              NavigationDestination(
                icon: Icon(Icons.folder),
                label: '文件',
              ),
              NavigationDestination(
                icon: Icon(Icons.playlist_play),
                label: '播放列表',
              ),
              NavigationDestination(
                icon: Icon(Icons.settings),
                label: '设置',
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class FileBrowserScreen extends StatefulWidget {
  const FileBrowserScreen({super.key});

  @override
  State<FileBrowserScreen> createState() => _FileBrowserScreenState();
}

class _FileBrowserScreenState extends State<FileBrowserScreen>
    with WidgetsBindingObserver, RouteAware {
  /// 目录加载开始时间（用于超时兜底，避免无限 loading）
  DateTime? _loadingSince;
  bool _resetCheckScheduled = false;
  bool _initialLoadRequested = false;

  @override
  void initState() {
    super.initState();
    // ✅ 监听应用生命周期，当应用回到前台时检查 loading 是否卡住
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();

    final provider = context.read<AppProvider>();

    // ✅ 首次显示且文件列表为空时，主动加载一次默认目录。
    // 注意：不能在 build 阶段直接调用（会触发 notifyListeners），改为帧后执行。
    if (!_initialLoadRequested &&
        provider.currentFiles.isEmpty &&
        !provider.isLoading &&
        provider.isLocalMode) {
      _initialLoadRequested = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        final p = context.read<AppProvider>();
        debugPrint('🔄 本地模式未加载目录，主动加载: ${p.currentPath}');
        p.navigateTo(p.currentPath);
      });
    } else if (!provider.isLocalMode && !provider.isSSHConnected) {
      debugPrint('⚠️ SSH未连接，建议切换到本地模式');
    }

    _checkAndResetLoading();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // ✅ 当应用恢复前台时，检查 loading 是否卡住
    if (state == AppLifecycleState.resumed) {
      debugPrint('🔄 应用恢复到前台，检查loading状态');
      _checkAndResetLoading();
    }
  }

  /// ✅ 仅在 loading 明显超时（20s）时才强制重置并重载。
  ///
  /// 旧实现每次 build 都无条件 reset，等于把正常的目录加载反复打断，
  /// 还会绕过防重复保护造成重复加载与 loading 圈闪烁。
  void _checkAndResetLoading() {
    final provider = context.read<AppProvider>();
    if (!provider.isLoading) {
      _loadingSince = null;
      return;
    }

    _loadingSince ??= DateTime.now();
    final elapsed = DateTime.now().difference(_loadingSince!);
    const timeout = Duration(seconds: 20);

    if (elapsed >= timeout) {
      debugPrint('⚠️ 目录加载超过 ${elapsed.inSeconds}s，强制重置并重载');
      _loadingSince = null;
      provider.resetLoadingState();

      if (provider.isLocalMode || provider.isSSHConnected) {
        final path = provider.currentPath;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted) return;
          final p = context.read<AppProvider>();
          p.navigateTo(path);
        });
      }
      return;
    }

    // 超时前继续观察（避免 loading 卡死却无人检查）
    if (!_resetCheckScheduled) {
      _resetCheckScheduled = true;
      Future.delayed(const Duration(seconds: 5), () {
        _resetCheckScheduled = false;
        if (mounted) _checkAndResetLoading();
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Consumer<AppProvider>(
          builder: (context, provider, child) {
            // ✅ 优化：顶部显示SSH连接名称或"本地"
            if (provider.isLocalMode) {
              return const Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.phone_android, size: 20),
                  SizedBox(width: 8),
                  Text('本地'),
                ],
              );
            } else {
              if (!provider.isSSHConnected) {
                return const Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(Icons.cloud_off, size: 20),
                    SizedBox(width: 8),
                    Text('未连接'),
                  ],
                );
              }
              // 显示SSH服务器名称（如果有）或地址
              final sshConfig = provider.sshService.currentConfig;
              final displayName = sshConfig?.name ?? sshConfig?.host ?? 'SSH';
              return Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(Icons.cloud, size: 20),
                  const SizedBox(width: 8),
                  Flexible(
                    child: Text(
                      displayName,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ],
              );
            }
          },
        ),
        leading: Consumer<AppProvider>(
          builder: (context, provider, child) {
            // 不在根目录时显示返回按钮
            final isAtRoot = provider.isLocalMode 
                ? (provider.currentPath == '/storage/emulated/0' || provider.currentPath.endsWith('/Android/data'))
                : (provider.currentPath == '/');
            
            final canNavigateBack = !isAtRoot && (provider.isLocalMode || provider.isSSHConnected);
            
            if (canNavigateBack) {
              return IconButton(
                icon: const Icon(Icons.arrow_back),
                onPressed: () {
                  provider.navigateToParent();
                },
              );
            }
            return const SizedBox.shrink();
          },
        ),
        actions: [
          // ✅ 新增：本地/SSH模式切换按钮
          Consumer<AppProvider>(
            builder: (context, provider, child) {
              return IconButton(
                icon: Icon(
                  provider.isLocalMode ? Icons.cloud : Icons.phone_android,
                  color: provider.isLocalMode ? Colors.blue : Colors.green,
                ),
                tooltip: provider.isLocalMode ? '切换到SSH远程' : '切换到本地文件',
                onPressed: () async {
                  if (provider.isLocalMode) {
                    await provider.switchToSSHMode();
                    if (!provider.isSSHConnected) {
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(
                          content: Text('请先配置并连接SSH服务器'),
                          duration: Duration(seconds: 2),
                        ),
                      );
                    }
                  } else {
                    final success = await provider.switchToLocalMode();
                    if (!success) {
                      ScaffoldMessenger.of(context).showSnackBar(
                        SnackBar(
                          content: const Text('需要存储权限才能访问本地文件'),
                          action: SnackBarAction(
                            label: '去设置',
                            onPressed: () {
                              // TODO: 打开应用设置页面
                            },
                          ),
                          duration: const Duration(seconds: 3),
                        ),
                      );
                    }
                  }
                },
              );
            },
          ),
          IconButton(
            icon: const Icon(Icons.refresh),
            onPressed: () {
              final provider = context.read<AppProvider>();
              if (provider.isLocalMode || provider.isSSHConnected) {
                provider.forceRefreshCurrentDirectory(); // ✅ 使用强制刷新
              }
            },
          ),
          IconButton(
            icon: const Icon(Icons.playlist_add),
            onPressed: () {
              final provider = context.read<AppProvider>();
              if (provider.isLocalMode || provider.isSSHConnected) {
                provider.addDirectoryToPlaylist(provider.currentPath);
                ScaffoldMessenger.of(context).showSnackBar(
                  const SnackBar(content: Text('已添加目录到播放列表')),
                );
              }
            },
          ),
        ],
      ),
      body: Consumer<AppProvider>(
        builder: (context, provider, child) {
          // ✅ 关键修复：监听 refreshCounter 变化，强制重建UI
          final refreshKey = ValueKey<int>(provider.refreshCounter);
          
          // ✅ 本地模式或SSH已连接时显示文件列表
          if (provider.isLocalMode) {
            // 本地文件模式
            if (provider.isLoading) {
              return Center(
                key: refreshKey, // ✅ 使用key强制重建
                child: const CircularProgressIndicator(),
              );
            }

            if (provider.currentFiles.isEmpty) {
              return Center(
                key: refreshKey, // ✅ 使用key强制重建
                child: const Text('此目录为空'),
              );
            }

            return ListView.builder(
              key: refreshKey, // ✅ 使用key强制重建
              itemCount: provider.currentFiles.length,
              itemBuilder: (context, index) {
                final file = provider.currentFiles[index];
                return FileListItem(file: file);
              },
            );
          } else {
            // SSH远程模式
            if (!provider.isSSHConnected) {
              return Center(
                key: refreshKey, // ✅ 使用key强制重建
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    const Icon(
                      Icons.cloud_off,
                      size: 64,
                      color: Colors.grey,
                    ),
                    const SizedBox(height: 16),
                    const Text(
                      '未连接到 SSH 服务器',
                      style: TextStyle(fontSize: 18),
                    ),
                    const SizedBox(height: 8),
                    ElevatedButton.icon(
                      onPressed: () {
                        Navigator.push(
                          context,
                          MaterialPageRoute(
                            builder: (_) => const SSHConfigScreen(),
                          ),
                        );
                      },
                      icon: const Icon(Icons.settings_ethernet),
                      label: const Text('配置 SSH'),
                    ),
                  ],
                ),
              );
            }

            if (provider.isLoading) {
              return Center(
                key: refreshKey, // ✅ 使用key强制重建
                child: const CircularProgressIndicator(),
              );
            }

            if (provider.currentFiles.isEmpty) {
              return Center(
                key: refreshKey, // ✅ 使用key强制重建
                child: const Text('此目录为空'),
              );
            }

            return ListView.builder(
              key: refreshKey, // ✅ 使用key强制重建
              itemCount: provider.currentFiles.length,
              itemBuilder: (context, index) {
                final file = provider.currentFiles[index];
                return FileListItem(file: file);
              },
            );
          }
        },
      ),
    );
  }
}

class SettingsScreen extends StatelessWidget {
  const SettingsScreen({super.key});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('设置'),
      ),
      body: ListView(
        children: [
          ListTile(
            leading: const Icon(Icons.settings_ethernet),
            title: const Text('SSH 服务器配置'),
            subtitle: const Text('管理 SSH 服务器连接配置'),
            trailing: const Icon(Icons.chevron_right),
            onTap: () {
              Navigator.push(
                context,
                MaterialPageRoute(
                  builder: (_) => const SSHConfigScreen(),
                ),
              );
            },
          ),
          const Divider(),
          Consumer<AppProvider>(
            builder: (context, provider, child) {
              final isTimerActive = provider.timerService.isSleepTimerActive || 
                                    provider.timerService.isFileCountTimerActive;
              
              return ListTile(
                leading: Icon(
                  isTimerActive ? Icons.timer : Icons.timer_outlined,
                  color: isTimerActive ? Colors.green : null,
                ),
                title: const Text('定时关闭'),
                subtitle: Text(
                  isTimerActive 
                    ? '定时已激活 - 点击管理或取消'
                    : '设置播放定时关闭',
                  style: TextStyle(
                    color: isTimerActive ? Colors.green : null,
                    fontWeight: isTimerActive ? FontWeight.w600 : null,
                  ),
                ),
                trailing: isTimerActive
                    ? Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          FilledButton.tonalIcon(
                            onPressed: () {
                              provider.stopTimer();
                              ScaffoldMessenger.of(context).showSnackBar(
                                const SnackBar(
                                  content: Text('已取消定时关闭'),
                                  duration: Duration(seconds: 2),
                                ),
                              );
                            },
                            icon: const Icon(Icons.cancel, size: 18),
                            label: const Text('取消'),
                            style: FilledButton.styleFrom(
                              backgroundColor: Colors.red.shade50,
                              foregroundColor: Colors.red,
                              padding: const EdgeInsets.symmetric(
                                horizontal: 12,
                                vertical: 8,
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          const Icon(Icons.chevron_right),
                        ],
                      )
                    : const Icon(Icons.chevron_right),
                onTap: () {
                  _showTimerDialog(context);
                },
              );
            },
          ),
          const Divider(),
          ListTile(
            leading: const Icon(Icons.import_export),
            title: const Text('备份与恢复'),
            subtitle: const Text('导出 / 导入播放列表与 SSH 服务器配置'),
            trailing: const Icon(Icons.chevron_right),
            onTap: () => _showPlaylistTransferSheet(context),
          ),
          const Divider(),
          Consumer<AppProvider>(
            builder: (context, provider, child) {
              return FutureBuilder<int>(
                future: provider.getCacheSize(),
                builder: (context, snapshot) {
                  final cacheSize = snapshot.data ?? 0;
                  final cacheSizeText = cacheSize > 0 
                      ? '${provider.cacheFileCount} 个文件 (${_formatFileSize(cacheSize)})'
                      : '${provider.cacheFileCount} 个文件';
                  
                  return ListTile(
                    leading: const Icon(Icons.delete_sweep),
                    title: const Text('清除缓存'),
                    subtitle: Text('预缓存当前/下一曲 · 当前缓存: $cacheSizeText'),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () {
                      _showClearCacheDialog(context);
                    },
                  );
                },
              );
            },
          ),
          const Divider(),
          const ListTile(
            leading: Icon(Icons.info),
            title: Text('关于'),
            subtitle: Text('SSH Player for Russ v1.3.4'),
          ),
        ],
      ),
    );
  }

  // ========== 播放列表导入 / 导出 ==========

  Future<void> _showPlaylistTransferSheet(BuildContext context) async {
    final action = await showModalBottomSheet<String>(
      context: context,
      builder: (_) => const PlaylistTransferSheet(),
    );
    if (!context.mounted || action == null) return;

    if (action == 'export') {
      await _exportPlaylists(context);
    } else if (action == 'import') {
      await _importPlaylists(context);
    }
  }

  Future<void> _exportPlaylists(BuildContext context) async {
    final provider = context.read<AppProvider>();
    final messenger = ScaffoldMessenger.of(context);

    try {
      final data = await provider.playlistTransferService.buildExport();
      if (data.isEmpty) {
        messenger.showSnackBar(const SnackBar(
          content: Text('还没有可导出的播放列表或 SSH 服务器'),
        ));
        return;
      }

      final uri = await FilePicker.saveFile(
        dialogTitle: '保存播放列表备份',
        fileName: provider.playlistTransferService.buildFileName(),
        bytes: Uint8List.fromList(utf8.encode(data.json)),
        mimeType: 'application/json',
      );

      if (uri == null) {
        messenger.showSnackBar(const SnackBar(content: Text('已取消导出')));
        return;
      }

      debugPrint('📤 备份已导出: $uri');
      final parts = <String>[];
      if (data.playlistCount > 0) {
        parts.add('${data.playlistCount} 个列表（${data.itemCount} 首曲目）');
      }
      if (data.sshConfigCount > 0) {
        parts.add('${data.sshConfigCount} 台 SSH 服务器');
      }
      messenger.showSnackBar(SnackBar(
        content: Text('✅ 已导出 ${parts.join('、')}（含明文密码，请妥善保管）'),
        backgroundColor: Colors.green,
        duration: const Duration(seconds: 4),
      ));
    } catch (e) {
      messenger.showSnackBar(SnackBar(
        content: Text('导出失败：$e'),
        backgroundColor: Colors.red,
        duration: const Duration(seconds: 6),
      ));
    }
  }

  Future<void> _importPlaylists(BuildContext context) async {
    final provider = context.read<AppProvider>();
    final messenger = ScaffoldMessenger.of(context);

    PlatformFile? file;
    try {
      // 不用 FileType.custom + ['json']：部分文件管理器不认识 application/json
      // 会把备份文件置灰，交由内容解析做格式校验更可靠
      file = await FilePicker.pickFile(
        dialogTitle: '选择播放列表备份（.json）',
      );
    } catch (e) {
      messenger.showSnackBar(SnackBar(
        content: Text('无法打开文件选择器：$e'),
        backgroundColor: Colors.red,
      ));
      return;
    }
    if (file == null) return;

    final length = await file.length();
    if (length != null && length > PlaylistTransferService.maxImportBytes) {
      messenger.showSnackBar(const SnackBar(
        content: Text('文件超过 5 MB，可能不是播放列表备份'),
      ));
      return;
    }

    String raw;
    try {
      raw = utf8.decode(await file.readAsBytes());
    } catch (e) {
      messenger.showSnackBar(SnackBar(
        content: Text('读取文件失败：$e'),
        backgroundColor: Colors.red,
      ));
      return;
    }

    PlaylistFilePreview preview;
    try {
      preview = provider.playlistTransferService.preview(raw);
    } on FormatException catch (e) {
      messenger.showSnackBar(SnackBar(
        content: Text('无法解析文件：${e.message}'),
        backgroundColor: Colors.red,
        duration: const Duration(seconds: 6),
      ));
      return;
    }

    if (!context.mounted) return;
    final confirmed = await _confirmImport(context, file.name, preview);
    if (confirmed != true || !context.mounted) return;

    BuildContext? loadingContext;
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) {
        loadingContext = dialogContext;
        return const AlertDialog(
          content: Row(
            children: [
              CircularProgressIndicator(),
              SizedBox(width: 20),
              Text('正在导入播放列表...'),
            ],
          ),
        );
      },
    );

    try {
      // 等对话框真正挂载后再开始写库，避免导入太快导致 loading 框无法关闭
      await WidgetsBinding.instance.endOfFrame;
      final result = await provider.importPlaylistsFromJson(raw);
      if (loadingContext != null && loadingContext!.mounted) {
        Navigator.pop(loadingContext!);
      }
      if (!context.mounted) return;
      _showImportResult(context, result);
    } catch (e) {
      if (loadingContext != null && loadingContext!.mounted) {
        Navigator.pop(loadingContext!);
      }
      messenger.showSnackBar(SnackBar(
        content: Text('导入失败：$e'),
        backgroundColor: Colors.red,
        duration: const Duration(seconds: 6),
      ));
    }
  }

  Future<bool?> _confirmImport(
    BuildContext context,
    String fileName,
    PlaylistFilePreview preview,
  ) {
    return showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('确认导入'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '文件：$fileName',
              style: const TextStyle(fontSize: 13),
              overflow: TextOverflow.ellipsis,
            ),
            if (preview.playlistCount > 0) ...[
              const SizedBox(height: 8),
              Text('包含 ${preview.playlistCount} 个播放列表，共 ${preview.itemCount} 首曲目'),
            ],
            if (preview.sshConfigCount > 0) ...[
              const SizedBox(height: 6),
              Text('包含 ${preview.sshConfigCount} 台 SSH 服务器：${_summarizeNames(preview.sshConfigNames)}'),
            ],
            if (preview.skippedItems > 0) ...[
              const SizedBox(height: 6),
              Text(
                '将忽略 ${preview.skippedItems} 条无效曲目',
                style: const TextStyle(fontSize: 12, color: Colors.grey),
              ),
            ],
            const SizedBox(height: 12),
            const Text(
              '已存在的服务器会跳过（不覆盖本机密码）；同名列表自动添加"(导入)"后缀。',
              style: TextStyle(fontSize: 12, color: Colors.grey),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('取消'),
          ),
          ElevatedButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('导入'),
          ),
        ],
      ),
    );
  }

  void _showImportResult(BuildContext context, PlaylistImportResult result) {
    final names = result.importedNames;
    final summary = names.length > 3
        ? '${names.take(3).join('、')} 等 ${names.length} 个'
        : names.join('、');

    showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('导入完成'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (result.playlistCount > 0)
              Text('已导入 ${result.playlistCount} 个播放列表，共 ${result.itemCount} 首曲目'),
            if (result.sshConfigCount > 0) ...[
              const SizedBox(height: 6),
              Text('已导入 ${result.sshConfigCount} 台 SSH 服务器'),
            ],
            if (result.skippedSshConfigs > 0) ...[
              const SizedBox(height: 6),
              Text(
                '跳过 ${result.skippedSshConfigs} 台已存在的服务器',
                style: const TextStyle(fontSize: 12, color: Colors.grey),
              ),
            ],
            if (summary.isNotEmpty) ...[
              const SizedBox(height: 6),
              Text(
                summary,
                style: const TextStyle(fontSize: 12, color: Colors.grey),
              ),
            ],
            if (result.skippedPlaylists > 0 || result.skippedItems > 0) ...[
              const SizedBox(height: 8),
              Text(
                '已跳过 ${result.skippedPlaylists} 个无效列表、${result.skippedItems} 条无效曲目',
                style: const TextStyle(fontSize: 12, color: Colors.grey),
              ),
            ],
            if (result.unmatchedSshPlaylists > 0) ...[
              const SizedBox(height: 8),
              Text(
                '其中 ${result.unmatchedSshPlaylists} 个 SSH 列表在本机找不到匹配的服务器，'
                '请先在"SSH 服务器配置"中添加同一主机后再加载。',
                style: TextStyle(fontSize: 12, color: Colors.orange.shade800),
              ),
            ],
            const SizedBox(height: 12),
            const Text(
              '可在"播放列表 → 已保存"中查看。',
              style: TextStyle(fontSize: 12),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('知道了'),
          ),
        ],
      ),
    );
  }

  /// 把名称列表压缩成“最多 3 个 + 等 N 台”
  String _summarizeNames(List<String> names) {
    if (names.length <= 3) return names.join('、');
    return '${names.take(3).join('、')} 等 ${names.length} 台';
  }

  void _showTimerDialog(BuildContext context) {
    showModalBottomSheet(
      context: context,
      builder: (context) => const TimerPickerSheet(),
    );
  }

  void _showClearCacheDialog(BuildContext context) {
    final provider = context.read<AppProvider>();
    
    showDialog(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('清除缓存'),
        content: FutureBuilder<int>(
          future: provider.getCacheSize(),
          builder: (context, snapshot) {
            final cacheSize = snapshot.data ?? 0;
            final sizeText = cacheSize > 0 ? _formatFileSize(cacheSize) : '0 B';
            
            return Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('当前缓存: ${provider.cacheFileCount} 个文件 ($sizeText)'),
                const SizedBox(height: 16),
                const Text(
                  '清除后将释放磁盘空间，但下次播放需要重新下载。',
                  style: TextStyle(fontSize: 13),
                ),
                const SizedBox(height: 8),
                const Text(
                  '提示：包括预缓存的当前曲目、下一条曲目及临时文件。',
                  style: TextStyle(fontSize: 12, color: Colors.grey),
                ),
              ],
            );
          },
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('取消'),
          ),
          ElevatedButton(
            onPressed: () async {
              // 显示加载指示器
              if (context.mounted) {
                Navigator.pop(context);
                showDialog(
                  context: context,
                  barrierDismissible: false,
                  builder: (ctx) => const AlertDialog(
                    content: Row(
                      children: [
                        CircularProgressIndicator(),
                        SizedBox(width: 20),
                        Text('正在清除缓存...'),
                      ],
                    ),
                  ),
                );
              }
              
              await provider.clearDownloadCache();
              
              if (context.mounted) {
                Navigator.pop(context); // 关闭加载对话框
                ScaffoldMessenger.of(context).showSnackBar(
                  const SnackBar(
                    content: Text('✅ 缓存已清除'),
                    backgroundColor: Colors.green,
                  ),
                );
              }
            },
            style: ElevatedButton.styleFrom(
              backgroundColor: Colors.red,
            ),
            child: const Text('清除'),
          ),
        ],
      ),
    );
  }
  
  /// 格式化文件大小
  String _formatFileSize(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    if (bytes < 1024 * 1024 * 1024) return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
  }
}

class TimerPickerSheet extends StatelessWidget {
  const TimerPickerSheet({super.key});

  @override
  Widget build(BuildContext context) {
    final provider = context.watch<AppProvider>();
    final isTimerActive = provider.timerService.isSleepTimerActive || provider.timerService.isFileCountTimerActive;

    return Container(
      padding: const EdgeInsets.all(16),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Text(
            '设置定时关闭',
            style: TextStyle(fontSize: 20, fontWeight: FontWeight.bold),
          ),
          if (isTimerActive)
            Container(
              margin: const EdgeInsets.only(top: 8, bottom: 16),
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                color: Colors.green.shade50,
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: Colors.green),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(Icons.timer, color: Colors.green, size: 16),
                  const SizedBox(width: 8),
                  Text(
                    '定时已设置',
                    style: TextStyle(
                      color: Colors.green.shade700,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ],
              ),
            ),
          const SizedBox(height: 16),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              _TimerButton(context, duration: const Duration(minutes: 15)),
              _TimerButton(context, duration: const Duration(minutes: 30)),
              _TimerButton(context, duration: const Duration(hours: 1)),
              _TimerButton(context, duration: const Duration(hours: 2)),
              _TimerButton(context, duration: const Duration(hours: 3)),
              _TimerButton(context, duration: const Duration(hours: 6)),
            ],
          ),
          const SizedBox(height: 16),
          OutlinedButton.icon(
            onPressed: () {
              _showCustomTimerDialog(context);
            },
            icon: const Icon(Icons.timer),
            label: const Text('播放 N 个文件后关闭'),
          ),
          const SizedBox(height: 8),
          TextButton.icon(
            onPressed: isTimerActive
                ? () {
                    context.read<AppProvider>().stopTimer();
                    Navigator.pop(context);
                    ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(content: Text('已取消定时关闭')),
                    );
                  }
                : null,
            icon: const Icon(Icons.cancel),
            label: const Text('取消定时'),
            style: TextButton.styleFrom(
              foregroundColor: isTimerActive ? Colors.red : Colors.grey,
            ),
          ),
        ],
      ),
    );
  }

  void _showCustomTimerDialog(BuildContext context) {
    final controller = TextEditingController();
    showDialog(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('播放 N 个文件后关闭'),
        content: TextField(
          controller: controller,
          keyboardType: TextInputType.number,
          decoration: const InputDecoration(
            labelText: '文件数量',
            hintText: '输入要播放的文件数量',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('取消'),
          ),
          ElevatedButton(
            onPressed: () {
              final count = int.tryParse(controller.text);
              if (count != null && count > 0) {
                context.read<AppProvider>().setFileCountTimer(count);
                // ✅ 只关闭对话框一次。旧实现连 pop 两次，会把设置页甚至首页一起关掉。
                Navigator.pop(dialogContext);
                // ✅ 用外层 context 弹提示，避免 pop 后使用已卸载的对话框 context
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(content: Text('将在播放 $count 个文件后关闭')),
                );
              }
            },
            child: const Text('确定'),
          ),
        ],
      ),
    );
  }
}

class _TimerButton extends StatelessWidget {
  final BuildContext context;
  final Duration duration;

  const _TimerButton(this.context, {required this.duration});

  @override
  Widget build(BuildContext context) {
    final label = _formatDuration(duration);
    return ElevatedButton(
      onPressed: () {
        context.read<AppProvider>().setSleepTimer(duration);
        Navigator.pop(context);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('将在 $label 后关闭')),
        );
      },
      child: Text(label),
    );
  }

  String _formatDuration(Duration d) {
    if (d.inHours > 0) {
      return '${d.inHours}小时${d.inMinutes % 60}分钟';
    }
    return '${d.inMinutes}分钟';
  }
}
