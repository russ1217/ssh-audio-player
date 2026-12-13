import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:ssh_audio_player/models/playlist.dart';
import 'package:ssh_audio_player/models/ssh_config.dart';
import 'package:ssh_audio_player/services/database_service.dart';
import 'package:ssh_audio_player/services/playlist_transfer_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late DatabaseService database;
  late PlaylistTransferService service;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    database = DatabaseService();
    service = PlaylistTransferService(database);
  });

  String sampleExport() => jsonEncode({
        'format': PlaylistTransferService.formatTag,
        'formatVersion': PlaylistTransferService.formatVersion,
        'playlists': [
          {
            'name': '本地收藏',
            'createdAt': '2026-01-02T03:04:05.000',
            'items': [
              {
                'filePath': '/music/a.mp3',
                'fileName': 'a.mp3',
                'addedAt': '2026-01-02T03:04:05.000',
              },
              {'filePath': '/music/b.flac'},
            ],
          },
          {
            'name': '远程歌单',
            'sshConfigSnapshot': {
              'host': 'nas.local',
              'port': 22,
              'username': 'russ',
              'name': 'NAS',
              'currentPath': '/music',
            },
            'items': [
              {'filePath': '/music/remote.mp3', 'fileName': 'remote.mp3'},
              // 同一路径重复出现，只保留一条
              {'filePath': '/music/remote.mp3', 'fileName': 'remote.mp3'},
              // 缺少 filePath，应被忽略
              {'fileName': '缺少路径'},
            ],
          },
        ],
      });

  group('文件解析', () {
    test('统计列表与曲目，重复路径与无效项被跳过', () {
      final preview = service.preview(sampleExport());

      expect(preview.playlistCount, 2);
      expect(preview.itemCount, 3);
      expect(preview.skippedItems, 2);
      expect(preview.names, ['本地收藏', '远程歌单']);
    });

    test('兼容裸数组格式与 BOM 前缀', () {
      final raw = '\uFEFF${jsonEncode([
            {
              'name': '数组格式',
              'items': [
                {'filePath': '/x/y.mp3'},
              ],
            },
          ])}';

      final preview = service.preview(raw);
      expect(preview.playlistCount, 1);
      expect(preview.itemCount, 1);
      expect(preview.names.single, '数组格式');
    });

    test('非法内容抛出 FormatException', () {
      expect(() => service.preview('not json'), throwsFormatException);
      expect(
        () => service.preview(jsonEncode({'playlists': []})),
        throwsFormatException,
      );
      expect(
        () => service.preview(jsonEncode({
          'format': 'other.app',
          'playlists': [
            {
              'items': [
                {'filePath': '/a.mp3'},
              ],
            },
          ],
        })),
        throwsFormatException,
      );
    });

    test('导出结果可被重新解析（往返一致）', () {
      final playlist = Playlist(
        id: '1',
        name: '我的列表',
        createdAt: DateTime(2026, 12, 11),
        items: [
          PlaylistItem(
            sshConfigId: '',
            filePath: '/a/b.mp3',
            fileName: 'b.mp3',
            addedAt: DateTime(2026, 12, 11),
          ),
        ],
      );

      final json = service.encodePlaylists([playlist]);
      final preview = service.preview(json);

      expect(preview.playlistCount, 1);
      expect(preview.itemCount, 1);
      expect(preview.names.single, '我的列表');
    });
  });

  group('写入数据库', () {
    test('本地列表不带 SSH 配置，远程列表保留快照', () async {
      final result = await service.importFromJson(sampleExport());

      expect(result.playlistCount, 2);
      expect(result.itemCount, 3);
      // 本机没有 nas.local 配置
      expect(result.unmatchedSshPlaylists, 1);

      final stored = await database.getPlaylists();
      expect(stored.length, 2);

      final local = stored.firstWhere((p) => p.name == '本地收藏');
      expect(local.sshConfigId, isNull);
      expect(local.sshConfigSnapshot, isNull);
      expect(local.items.every((item) => item.sshConfigId.isEmpty), isTrue);

      final remote = stored.firstWhere((p) => p.name == '远程歌单');
      expect(remote.sshConfigId, isNotNull);
      expect(remote.sshConfigSnapshot?['host'], 'nas.local');
      expect(remote.items.length, 1);
      expect(remote.items.first.sshConfigId, remote.sshConfigId);
    });

    test('同名列表追加"(导入)"后缀，续次导入递增编号', () async {
      await database.createPlaylist('远程歌单');

      await service.importFromJson(sampleExport());
      await service.importFromJson(sampleExport());

      final names = (await database.getPlaylists()).map((p) => p.name).toList();
      expect(names, contains('远程歌单'));
      expect(names, contains('远程歌单 (导入)'));
      expect(names, contains('远程歌单 (导入 2)'));
    });

    test('按 host + port + username 复用本机 SSH 配置', () async {
      await database.insertSSHConfig(SSHConfig(
        id: 'cfg-1',
        name: 'NAS',
        host: 'nas.local',
        port: 22,
        username: 'russ',
      ));

      final result = await service.importFromJson(sampleExport());
      expect(result.unmatchedSshPlaylists, 0);

      final remote = (await database.getPlaylists())
          .firstWhere((p) => p.name == '远程歌单');
      expect(remote.sshConfigId, 'cfg-1');
      expect(remote.items.first.sshConfigId, 'cfg-1');
    });

    test('没有任何有效曲目时拒绝导入', () async {
      final raw = jsonEncode([
        {
          'name': '空列表',
          'items': <dynamic>[],
        },
      ]);

      await expectLater(
        service.importFromJson(raw),
        throwsFormatException,
      );
      expect(await database.getPlaylists(), isEmpty);
    });
  });

  group('SSH 服务器备份', () {
    test('导出包含服务器凭据并标记明文', () async {
      await database.insertSSHConfig(SSHConfig(
        id: 'c1',
        name: 'NAS',
        host: 'nas.local',
        port: 2222,
        username: 'russ',
        password: 'secret',
        initialPath: '/music',
      ));

      final data = await service.buildExport();
      expect(data.sshConfigCount, 1);

      final map = jsonDecode(data.json) as Map<String, dynamic>;
      expect(map['includesCredentials'], isTrue);
      final configs = map['sshConfigs'] as List<dynamic>;
      expect(configs.length, 1);
      expect(configs.single['host'], 'nas.local');
      expect(configs.single['port'], 2222);
      expect(configs.single['password'], 'secret');
      expect(configs.single['initialPath'], '/music');
    });

    test('preview 能统计服务器数量', () {
      final raw = jsonEncode({
        'format': PlaylistTransferService.formatTag,
        'playlists': <dynamic>[],
        'sshConfigs': [
          {
            'name': 'NAS',
            'host': 'nas.local',
            'port': 22,
            'username': 'russ',
            'password': 'p',
          },
        ],
      });

      final preview = service.preview(raw);
      expect(preview.playlistCount, 0);
      expect(preview.sshConfigCount, 1);
      expect(preview.sshConfigNames, ['NAS']);
    });

    test('导入服务器后播放列表直接绑定，无需重新输入密码', () async {
      final raw = jsonEncode({
        'format': PlaylistTransferService.formatTag,
        'sshConfigs': [
          {
            'name': 'NAS',
            'host': 'nas.local',
            'port': 22,
            'username': 'russ',
            'password': 'secret',
          },
        ],
        'playlists': [
          {
            'name': '远程歌单',
            'sshConfigSnapshot': {
              'host': 'nas.local',
              'port': 22,
              'username': 'russ',
              'currentPath': '/music',
            },
            'items': [
              {'filePath': '/music/a.mp3'},
            ],
          },
        ],
      });

      final result = await service.importFromJson(raw);
      expect(result.sshConfigCount, 1);
      expect(result.unmatchedSshPlaylists, 0);

      final configs = await database.getSSHConfigs();
      expect(configs.single.password, 'secret');

      final playlist = (await database.getPlaylists()).single;
      expect(playlist.sshConfigId, configs.single.id);
      expect(playlist.items.single.sshConfigId, configs.single.id);
    });

    test('已存在的服务器会被跳过，不覆盖本机密码', () async {
      await database.insertSSHConfig(SSHConfig(
        id: 'local-1',
        name: 'NAS',
        host: 'nas.local',
        port: 22,
        username: 'russ',
        password: 'local-pass',
      ));

      final raw = jsonEncode({
        'sshConfigs': [
          {
            'name': 'NAS',
            'host': 'nas.local',
            'port': 22,
            'username': 'russ',
            'password': 'backup-pass',
          },
        ],
        'playlists': <dynamic>[],
      });

      final result = await service.importFromJson(raw);
      expect(result.sshConfigCount, 0);
      expect(result.skippedSshConfigs, 1);

      final configs = await database.getSSHConfigs();
      expect(configs.single.password, 'local-pass');
    });

    test('只有 SSH 配置也能导入，缺省字段合理填充', () async {
      final raw = jsonEncode({
        'sshConfigs': [
          {'host': 'h', 'username': 'u', 'password': 'p'},
        ],
      });

      final result = await service.importFromJson(raw);
      expect(result.sshConfigCount, 1);
      expect(result.playlistCount, 0);

      final config = (await database.getSSHConfigs()).single;
      expect(config.host, 'h');
      expect(config.port, 22);
      expect(config.name, 'u@h');
      expect(config.password, 'p');
      expect(config.initialPath, '/');
    });
  });
}
