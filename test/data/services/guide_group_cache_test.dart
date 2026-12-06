import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:moonfin/data/services/guide_group_cache.dart';

void main() {
  test('group cache survives restart, isolates accounts and tolerates eviction or corruption', () async {
    final dir = await Directory.systemTemp.createTemp('guide-groups');
    addTearDown(() => dir.delete(recursive: true));
    GuideGroupCache restart() => GuideGroupCache(directory: () async => dir);
    const account = ('https://server', 'viewer');
    const groups = {
      '1': {'Sports', 'Local | Québec'},
    };
    final cache = restart();
    await cache.write(account, groups, revision: 2);
    await cache.write(account, {}, revision: 1);
    expect(await restart().read(account), groups);
    expect(await restart().read(('https://other', 'viewer')), isEmpty);
    expect(await restart().read(('https://server', 'other')), isEmpty);
    final file = dir.listSync().single as File;
    await file.writeAsString('{"1":[42]}');
    expect(await restart().read(account), isEmpty);
    await restart().write(account, {}, revision: 3);
    expect(await file.exists(), isFalse);
    expect(await restart().read(account), isEmpty);
  });
}
