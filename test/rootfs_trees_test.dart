@TestOn('!windows')
library;

import 'dart:io';

import 'package:fl_tty/fl_tty.dart';
import 'package:fl_tty/src/rootfs/rootfs_trees.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory container;

  setUp(() async {
    container = await Directory.systemTemp.createTemp('sbm-trees-');
  });

  tearDown(() => RootfsTrees.remove(container));

  /// A system as a package manager leaves it: directories without owner write.
  Directory system(String name, {String version = '1', bool marker = true}) {
    final root = Directory('${container.path}/$name');
    final bin = Directory('${root.path}/usr/bin')..createSync(recursive: true);
    File('${bin.path}/sh').writeAsStringSync(version);
    if (marker) File('${root.path}/${LinuxProfile.marker}').writeAsStringSync(version);
    chmodGuestFile(bin.path, 0x16D); // 0555
    chmodGuestFile('${root.path}/usr', 0x16D);
    return root;
  }

  List<String> names() =>
      container.listSync(followLinks: false).map((e) => e.path.split('/').last).toList()..sort();

  String versionOf(String name) =>
      File('${container.path}/$name/usr/bin/sh').readAsStringSync();

  test('a read-only directory does not stop a removal', () async {
    final root = system('rocky');
    expect(() => root.deleteSync(recursive: true), throwsA(isA<PathAccessException>()));
    await RootfsTrees.remove(root);
    expect(names(), isEmpty);
  });

  test('nothing a guest links to is touched', () async {
    final outside = Directory('${container.path}/outside')..createSync();
    File('${outside.path}/kept').writeAsStringSync('');
    chmodGuestFile(outside.path, 0x16D);
    final root = Directory('${container.path}/rocky')..createSync();
    final locked = Directory('${root.path}/locked')..createSync();
    Link('${locked.path}/out').createSync(outside.path);
    chmodGuestFile(locked.path, 0x16D);

    await RootfsTrees.remove(root);
    expect(names(), ['outside']);
    expect(File('${outside.path}/kept').existsSync(), true);
    expect(outside.statSync().mode & 0x1ff, 0x16D);
  });

  test('an update leaves the new system and nothing else', () async {
    system('rocky', version: '10.2');
    final staging = RootfsTrees.stagingPath(container.path, 'rocky');
    system(staging.split('/').last, version: '10.3');
    await RootfsTrees.commit(container.path, 'rocky', staging, replacing: true);
    expect(names(), ['rocky']);
    expect(versionOf('rocky'), '10.3');
  });

  test('a failed update puts the system back', () async {
    system('rocky', version: '10.2');
    await expectLater(
      RootfsTrees.commit(container.path, 'rocky', '${container.path}/.gone', replacing: true),
      throwsA(isA<FileSystemException>()),
    );
    expect(names(), ['rocky']);
    expect(versionOf('rocky'), '10.2');
  });

  test('a system is deleted, one an older version left behind too', () async {
    system('rocky');
    system('rocky.previous-a.previous-b');
    await RootfsTrees.discard(container.path, 'rocky.previous-a.previous-b');
    expect(names(), ['rocky']);
  });

  test('a sweep clears leftovers and restores an interrupted update', () async {
    system('alpine', version: 'new');
    system('.alpine.previous-a', version: 'old');
    system('.rocky.previous-b', version: '10.2');
    system('.rocky.install-c', version: '10.3');
    system('.trash-d');
    system('.unpack-e');
    system('ubuntu.previous-f', marker: false);
    system('ubuntu.previous-g');

    await (await RootfsTrees.sweep(container.path)).deleted;
    expect(names(), ['alpine', 'rocky', 'ubuntu.previous-g']);
    expect(versionOf('alpine'), 'new');
    expect(versionOf('rocky'), '10.2');
  });

  test('a replaced system stops being one before it is deleted', () async {
    system('rocky', version: 'new');
    system('.rocky.previous-a', version: 'old');
    final swept = await RootfsTrees.sweep(container.path);
    expect(names().where((e) => e.contains('.previous-')), isEmpty);
    await swept.deleted;
    expect(names(), ['rocky']);
  });

  test('a sweep without a container does nothing', () async {
    await (await RootfsTrees.sweep('${container.path}/none')).deleted;
  });
}
