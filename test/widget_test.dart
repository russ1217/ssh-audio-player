// 基础单元测试：原本这里是 Flutter 模板的 Counter 测试，
// 但本项目没有计数器，`flutter test` 必然失败。
// 这里改为验证缓存键生成的稳定性（纯 Dart，不依赖平台插件）。

import 'package:flutter_test/flutter_test.dart';
import 'package:ssh_audio_player/services/audio_cache_service.dart';
import 'package:ssh_audio_player/services/ssh_service.dart';

void main() {
  group('AudioCacheService.cacheKey', () {
    test('相同远程路径得到稳定键，不同路径得到不同键', () {
      final service = AudioCacheService(SSHService());

      final key1 = service.cacheKey('/music/中文 名称.mp3');
      final key2 = service.cacheKey('/music/中文 名称.mp3');
      final key3 = service.cacheKey('/music/another.mp3');

      expect(key1, key2);
      expect(key1, isNot(key3));
    });

    test('缓存键为 16 位十六进制串', () {
      final service = AudioCacheService(SSHService());
      final key = service.cacheKey('/a/b/c.flac');

      expect(key.length, 16);
      expect(RegExp(r'^[0-9a-f]{16}$').hasMatch(key), isTrue);
    });
  });
}
